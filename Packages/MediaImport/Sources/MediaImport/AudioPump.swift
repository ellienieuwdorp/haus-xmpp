import AVFoundation
import CoreMedia
import Foundation
import WebMDemux

// Decodes the audio track and appends it as stereo PCM on one gapless timeline that starts with the video.
// Unchecked: the conversion's task group runs it in one child task and touches it nowhere else.
final class AudioPump: Pump, @unchecked Sendable {
    // Other rates are resampled by the writer: AAC at 192 kb/s needs one of these, and VideoTranscoder resamples
    // to 44.1 kHz anyway.
    private static let aacRates: Set = [44_100, 48_000]

    let outputRate: Int
    var input: WriterInput?
    private let source: WebMSource
    private let track: WebMTrack
    private let decoder: AudioDecoder
    private let limit: Int64?
    private let format: CMAudioFormatDescription

    init(source: WebMSource, track: WebMTrack, codec: AudioCodec, limit: Int64?) throws {
        self.source = source; self.track = track; self.limit = limit
        decoder = try AudioDecoder(codec: codec, codecPrivate: track.codecPrivate,
                                   sampleRate: Int(track.audio?.samplingFrequency ?? 48_000),
                                   channelCount: Int(track.audio?.channels ?? 2))
        outputRate = Self.aacRates.contains(decoder.sampleRate) ? decoder.sampleRate : 48_000
        format = try Self.stereoFormat(rate: decoder.sampleRate)
    }

    func run() async throws -> PumpEnd {
        guard let input else { throw MediaImportError.undecodable }
        let reader = try WebMReader(url: source.url)
        let rate = Int64(decoder.sampleRate)
        var timeline = Timeline(limit: limit.map { $0 * rate / 1_000_000_000 })
        while let frame = try reader.nextFrame(), !timeline.isFull {
            try Task.checkCancellation()
            guard frame.trackNumber == track.number else { continue }
            // Opus's pre-skip is in CodecDelay too; the decoder drops those samples, so the block's time moves back.
            let time = frame.timestamp - Int64(track.codecDelay) - source.start
            if let limit, time >= limit { timeline.isCut = true; break }
            let packetTime = CMTime(value: time, timescale: 1_000_000_000)
            guard let chunk = try decoder.decode(frame.data, presentationTime: packetTime) else { continue }
            var samples = StereoMix.stereo(chunk.samples, channels: chunk.channelCount)
            if let padding = frame.discardPadding, padding > 0 {
                samples.removeLast(min(samples.count / 2, Int(padding * rate / 1_000_000_000)) * 2)
            }
            let start = chunk.presentationTime.convertScale(1_000_000_000, method: .roundHalfAwayFromZero).value
                * rate / 1_000_000_000
            let (silence, kept) = place(samples, startingAt: start, written: timeline.written)
            // A long gap goes in one-second pieces, so a file cannot make one huge buffer.
            var gap = silence
            while gap > 0, !timeline.isFull {
                let piece = min(gap, rate)
                try await append(timeline.take([Float](repeating: 0, count: Int(piece) * 2)), to: input, at: &timeline)
                gap -= piece
            }
            try await append(timeline.take(kept), to: input, at: &timeline)
        }
        input.input.markAsFinished()
        return PumpEnd(end: CMTime(value: timeline.written, timescale: CMTimeScale(rate)), isCut: timeline.isCut)
    }

    // Stereo frames written so far, and where the length cap stops them.
    private struct Timeline {
        let limit: Int64?
        var written: Int64 = 0
        var isCut = false
        var isFull: Bool { limit.map { written >= $0 } ?? false }

        // What of `samples` fits before the cap.
        mutating func take(_ samples: [Float]) -> [Float] {
            guard let limit, written + Int64(samples.count / 2) > limit else { return samples }
            isCut = true
            return Array(samples.prefix(Int(max(0, limit - written)) * 2))
        }
    }

    private func append(_ samples: [Float], to input: WriterInput, at timeline: inout Timeline) async throws {
        guard !samples.isEmpty else { return }
        let buffer = try sampleBuffer(samples, at: timeline.written)
        try await input.ready()
        try input.appended(input.input.append(buffer))
        timeline.written += Int64(samples.count / 2)
    }

    // Packet times are rounded and Vorbis blocks overlap, so a chunk within its own length or 50 ms of where the last
    // one ended follows on; a real gap is filled with silence and an overlap loses its start, keeping sync with the
    // video. Returns the silent frames to put first and the samples to keep.
    private func place(_ samples: [Float], startingAt start: Int64, written: Int64) -> (Int64, [Float]) {
        let frames = Int64(samples.count / 2)
        let slack = max(frames, Int64(decoder.sampleRate) / 20)
        if written == 0, start <= 0 {
            return (0, Array(samples.dropFirst(Int(min(-start, frames)) * 2)))
        }
        if written == 0 || start > written + slack {
            return (start - written, samples)
        }
        if start < written - slack {
            return (0, Array(samples.dropFirst(Int(min(written - start, frames)) * 2)))
        }
        return (0, samples)
    }

    private func sampleBuffer(_ samples: [Float], at frame: Int64) throws -> CMSampleBuffer {
        let length = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: length,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              samples.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress.unsafelyUnwrapped,
                                                                      blockBuffer: block, offsetIntoDestination: 0,
                                                                      dataLength: length) }) == noErr else {
            throw MediaImportError.undecodable
        }
        var buffer: CMSampleBuffer?
        let time = CMTime(value: frame, timescale: CMTimeScale(decoder.sampleRate))
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: samples.count / 2,
            presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &buffer) == noErr, let buffer else {
            throw MediaImportError.undecodable
        }
        return buffer
    }

    private static func stereoFormat(rate: Int) throws -> CMAudioFormatDescription {
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &description, layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format) == noErr, let format else {
            throw MediaImportError.undecodable
        }
        return format
    }
}

// Interleaved samples in Vorbis channel order, which Opus's mapping family 1 shares, down to stereo. Centre and
// surround channels join both sides at -3 dB, the LFE is left out, and each side is scaled so it cannot clip.
enum StereoMix {
    private static let half = Float(0.5.squareRoot())

    static func stereo(_ samples: [Float], channels: Int) -> [Float] {
        switch channels {
        case 2: return samples
        case 1: return samples.flatMap { [$0, $0] }
        default:
            let gains = weights(channels)
            let leftScale = 1 / gains.reduce(0) { $0 + $1.left }, rightScale = 1 / gains.reduce(0) { $0 + $1.right }
            let frames = samples.count / channels
            var out = [Float](repeating: 0, count: frames * 2)
            for frame in 0..<frames {
                var left: Float = 0, right: Float = 0
                for channel in 0..<channels {
                    let sample = samples[frame * channels + channel]
                    left += sample * gains[channel].left
                    right += sample * gains[channel].right
                }
                out[frame * 2] = left * leftScale
                out[frame * 2 + 1] = right * rightScale
            }
            return out
        }
    }

    // Per channel, its share of left and right (RFC 7845 section 5.1.1.2 for the order).
    private static func weights(_ channels: Int) -> [(left: Float, right: Float)] {
        let left: (Float, Float) = (1, 0), right: (Float, Float) = (0, 1), centre = (half, half)
        let sideLeft = (half, Float(0)), sideRight = (Float(0), half), none: (Float, Float) = (0, 0)
        switch channels {
        case 3: return [left, centre, right]
        case 4: return [left, right, sideLeft, sideRight]
        case 5: return [left, centre, right, sideLeft, sideRight]
        case 6: return [left, centre, right, sideLeft, sideRight, none]
        case 7: return [left, centre, right, sideLeft, sideRight, centre, none]
        case 8: return [left, centre, right, sideLeft, sideRight, sideLeft, sideRight, none]
        // Beyond 7.1 the order is the application's; the first two channels are the front pair.
        default: return [left, right] + Array(repeating: none, count: max(0, channels - 2))
        }
    }
}

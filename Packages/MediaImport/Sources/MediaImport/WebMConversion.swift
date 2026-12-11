import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Converts a WebM or Matroska file into an MP4 AVFoundation opens, to edit and encode from: HEVC, Main 10 with its
/// colour tags for video deeper than 8 bits, and AAC stereo audio, all at a high rate.
public enum WebMConversion {
    public struct Output: Sendable, Equatable {
        /// The copy's length.
        public let seconds: Double
        /// True when the copy stops at `maximumSeconds` before the source ends.
        public let isCut: Bool
    }

    // An editing intermediate, encoded once more before it is sent at no more than 0.12 bits per pixel per frame
    // (VideoSizePlan), so it aims well above that.
    static let bitsPerPixel = 0.18
    static let lowestBitsPerPixel = 0.1
    // Long sources get less, down to the lowest rate, so the copy stays near this size on disk.
    static let sizeBudget = 1 << 30
    // Twice the source's own rate keeps what the source holds; more only grows the file.
    static let sourceRateShare = 2.0
    static let audioBitRate = 192_000
    static let keyFrameSeconds = 1.0

    /// Writes the copy to `output`, which must not exist, from the source's first video frame on, stopping at
    /// `maximumSeconds`. Faster sources drop pictures to `maximumFrameRate`, at most 60. Cancellation and the deadline
    /// stop it promptly and delete what was written. `progress` gets the fraction done, from the pump's own thread.
    public static func convert<C: Clock<Duration>>(
        _ source: WebMSource, to output: URL, maximumSeconds: Double? = nil,
        maximumFrameRate: Double = WebMSource.maximumFrameRate, threading: DecoderThreading = .frugal,
        deadline: Duration, clock: C, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Output {
        do {
            let cap = maximumFrameRate > 0 ? min(maximumFrameRate, WebMSource.maximumFrameRate)
                : WebMSource.maximumFrameRate
            let job = try Job(source, to: output, maximumSeconds: maximumSeconds,
                              frameRate: pictureRate(source.frameRate, cap: cap), threading: threading,
                              progress: progress)
            return try await job.run(deadline: deadline, clock: clock)
        } catch {
            // Absent when the writer never started.
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    // A writer with its inputs and a pump for each track.
    private struct Job {
        let writer: AVAssetWriter
        let video: VideoPump
        let audio: AudioPump?

        init(_ source: WebMSource, to output: URL, maximumSeconds: Double?, frameRate: Double,
             threading: DecoderThreading, progress: @escaping @Sendable (Double) -> Void) throws {
            let limit = maximumSeconds.map { Int64(max(0, $0) * 1e9) }
            let total = [source.seconds, maximumSeconds].compactMap(\.self).min()
            writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
            writer.shouldOptimizeForNetworkUse = false

            let settings = videoSettings(source, frameRate: frameRate, writer: writer)
            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            videoInput.expectsMediaDataInRealTime = false
            writer.add(videoInput)
            video = VideoPump(source: source, limit: limit, total: total, frameRate: frameRate, threading: threading,
                              progress: progress, input: WriterInput(videoInput, writer: writer),
                              adaptor: AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput))
            guard let track = source.audio, let codec = source.audioCodec else { audio = nil; return }
            let pump = try AudioPump(source: source, track: track, codec: codec, limit: limit)
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: pump.outputRate, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: audioBitRate,
            ])
            audioInput.expectsMediaDataInRealTime = false
            writer.add(audioInput)
            pump.input = WriterInput(audioInput, writer: writer)
            audio = pump
        }

        func run<C: Clock<Duration>>(deadline: Duration, clock: C) async throws -> Output {
            guard writer.startWriting() else { throw writer.error ?? MediaImportError.undecodable }
            writer.startSession(atSourceTime: .zero)
            do {
                let ends = try await pump(deadline: deadline, clock: clock)
                try Task.checkCancellation()
                let end = ends.map(\.end).max() ?? .zero
                writer.endSession(atSourceTime: end)
                await writer.finishWriting()
                guard writer.status == .completed else { throw writer.error ?? MediaImportError.undecodable }
                return Output(seconds: end.seconds, isCut: ends.contains(where: \.isCut))
            } catch {
                if writer.status == .writing { writer.cancelWriting() }
                throw error
            }
        }

        // The writer interleaves its inputs and holds one back until the other catches up, so each track has its
        // own reader and pump rather than one loop in file order feeding both.
        private func pump<C: Clock<Duration>>(deadline: Duration, clock: C) async throws -> [PumpEnd] {
            let pumps: [any Pump] = [video] + (audio.map { [$0] } ?? [])
            return try await withThrowingTaskGroup(of: PumpEnd?.self) { group in
                for pump in pumps { group.addTask { try await pump.run() } }
                group.addTask { try await clock.sleep(for: deadline); return nil }
                var ends: [PumpEnd] = []
                while let end = try await group.next() {
                    guard let end else { throw MediaImportError.timedOut }
                    ends.append(end)
                    if ends.count == pumps.count { group.cancelAll(); break }
                }
                return ends
            }
        }
    }

    // The source's rate divided by the smallest whole number that brings it to `cap`, so kept pictures stay evenly
    // spaced: 59.94 becomes 29.97, where a grid of 30 would keep two pictures a 60th apart every 17 seconds. A rate
    // a hair above the cap counts as the cap. The cap itself when the source's rate is unknown.
    static func pictureRate(_ source: Double?, cap: Double) -> Double {
        guard let source, source > 0 else { return cap }
        return source / max(1, (source / cap - 0.01).rounded(.up))
    }

    static func videoSettings(_ source: WebMSource, frameRate: Double, writer: AVAssetWriter) -> [String: Any] {
        let rate = min(source.frameRate ?? 30, frameRate)
        let pixels = Double(source.width * source.height)
        var bitRate = pixels * rate * bitsPerPixel
        if let seconds = source.seconds, seconds > 0 {
            bitRate = max(min(bitRate, Double(sizeBudget) * 8 / seconds), pixels * rate * lowestBitsPerPixel)
        }
        if let own = source.bitRate { bitRate = min(bitRate, Double(own) * sourceRateShare) }
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: Int(bitRate),
            AVVideoProfileLevelKey: source.isHighBitDepth ? kVTProfileLevel_HEVC_Main10_AutoLevel as String
                : kVTProfileLevel_HEVC_Main_AutoLevel as String,
            AVVideoExpectedSourceFrameRateKey: rate,
            AVVideoMaxKeyFrameIntervalDurationKey: keyFrameSeconds,
            // No B-frames: the encoder holds fewer pictures, and an editor scrubs a copy without them faster.
            AVVideoAllowFrameReorderingKey: false,
        ]
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: source.width,
            AVVideoHeightKey: source.height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        // The hardware encoder sets the pace at 1080p, and this raises its rate by half. The copy's bitrate leaves room
        // for the quality it gives up.
        compression[kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String] = true
        let fast = settings.merging([AVVideoCompressionPropertiesKey: compression]) { $1 }
        if writer.canApply(outputSettings: fast, forMediaType: .video) { settings = fast }
        // The writer refuses tags it has no constant for; the copy then goes untagged and is read as BT.709.
        let tagged = settings.merging([AVVideoColorPropertiesKey: colourProperties(source.colour)]) { $1 }
        if writer.canApply(outputSettings: tagged, forMediaType: .video) { settings = tagged }
        return settings
    }

    private static func colourProperties(_ colour: VideoColour) -> [String: String] {
        var properties: [String: String] = [:]
        if let code = colour.primaries, let name = CVColorPrimariesGetStringForIntegerCodePoint(Int32(code)) {
            properties[AVVideoColorPrimariesKey] = name.takeUnretainedValue() as String
        }
        if let code = colour.transfer, let name = CVTransferFunctionGetStringForIntegerCodePoint(Int32(code)) {
            properties[AVVideoTransferFunctionKey] = name.takeUnretainedValue() as String
        }
        if let code = colour.matrix, let name = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(code)) {
            properties[AVVideoYCbCrMatrixKey] = name.takeUnretainedValue() as String
        }
        return properties
    }
}

struct PumpEnd: Sendable {
    // The copy's time where the track's last sample ends.
    let end: CMTime
    let isCut: Bool
}

protocol Pump: Sendable {
    func run() async throws -> PumpEnd
}

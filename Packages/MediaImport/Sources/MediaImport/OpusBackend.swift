import AudioToolbox
import Foundation

// Opus through AudioToolbox's decoder, at 48 kHz. The first `preSkip` frames of output are encoder delay and are
// dropped (RFC 7845 section 4.2).
final class OpusBackend: AudioBackend {
    static let rate = 48_000
    // RFC 6716 caps a packet at 120 ms.
    private static let maxPacketFrames = 5_760

    let sampleRate = OpusBackend.rate
    let channelCount: Int
    private let converter: AudioConverterRef
    private var framesToSkip: Int
    private var isFirstPacket = true
    private let gain: Float

    init(head: Data?, channelCount fallbackChannels: Int) throws(MediaImportError) {
        let header = try head.map { (head) throws(MediaImportError) in try OpusHead(head) }
            ?? OpusHead(channelCount: fallbackChannels)
        channelCount = header.channelCount
        framesToSkip = header.preSkip
        gain = header.outputGain
        var input = AudioStreamBasicDescription(
            mSampleRate: Double(Self.rate), mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channelCount), mBitsPerChannel: 0,
            mReserved: 0)
        let frameBytes = UInt32(MemoryLayout<Float>.size * channelCount)
        var output = AudioStreamBasicDescription(
            mSampleRate: Double(Self.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: frameBytes,
            mFramesPerPacket: 1, mBytesPerFrame: frameBytes, mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 32, mReserved: 0)
        var created: AudioConverterRef?
        guard AudioConverterNew(&input, &output, &created) == noErr, let created else {
            throw .unsupportedCodec("A_OPUS")
        }
        converter = created
        if header.mappingFamily != 0, let head {
            let status = head.withUnsafeBytes { bytes in
                AudioConverterSetProperty(created, kAudioConverterDecompressionMagicCookie, UInt32(bytes.count),
                                          bytes.baseAddress.unsafelyUnwrapped)
            }
            guard status == noErr else { throw .unsupportedCodec("A_OPUS") }
        }
    }

    deinit {
        AudioConverterDispose(converter)
    }

    func decode(_ packet: Data) throws(MediaImportError) -> (samples: [Float], droppedFrames: Int) {
        guard let frames = OpusHead.frameCount(of: packet) else { throw .undecodable }
        var samples = [Float](repeating: 0, count: Self.maxPacketFrames * channelCount)
        var produced = UInt32(Self.maxPacketFrames)
        var description = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: UInt32(frames), mDataByteSize: UInt32(packet.count))
        let status = packet.withUnsafeBytes { bytes in
            samples.withUnsafeMutableBytes { pcm in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channelCount), mDataByteSize: UInt32(pcm.count), mData: pcm.baseAddress))
                return withUnsafeMutablePointer(to: &description) { description in
                    var source = PacketSource(bytes: bytes, description: description)
                    return AudioConverterFillComplexBuffer(converter, PacketSource.supply, &source, &produced, &list, nil)
                }
            }
        }
        guard status == noErr || status == PacketSource.exhausted else { throw .undecodable }
        // AudioToolbox discards the first 120 frames of a stream itself, without reporting them as prime frames;
        // whatever the first packet comes up short counts toward the pre-skip.
        let swallowed = isFirstPacket ? max(frames - Int(produced), 0) : 0
        isFirstPacket = false
        framesToSkip = max(framesToSkip - swallowed, 0)
        let dropped = min(framesToSkip, Int(produced))
        framesToSkip -= dropped
        samples.removeSubrange(Int(produced) * channelCount..<samples.count)
        samples.removeSubrange(0..<dropped * channelCount)
        if gain != 1 { for index in samples.indices { samples[index] *= gain } }
        return (samples, swallowed + dropped)
    }
}

// Hands AudioConverter one packet, then reports that no more input is ready, which ends the fill without ending
// the stream.
private struct PacketSource {
    static let exhausted: OSStatus = 0x6d6f_7265 // 'more'

    let bytes: UnsafeRawBufferPointer
    let description: UnsafeMutablePointer<AudioStreamPacketDescription>
    var supplied = false

    static let supply: AudioConverterComplexInputDataProc = { _, packets, list, descriptions, context in
        guard let source = context?.assumingMemoryBound(to: PacketSource.self) else { return PacketSource.exhausted }
        guard !source.pointee.supplied else {
            packets.pointee = 0
            return PacketSource.exhausted
        }
        source.pointee.supplied = true
        packets.pointee = 1
        list.pointee.mNumberBuffers = 1
        list.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: source.pointee.bytes.baseAddress)
        list.pointee.mBuffers.mDataByteSize = UInt32(source.pointee.bytes.count)
        descriptions?.pointee = source.pointee.description
        return noErr
    }
}

// The Opus identification header as Matroska's CodecPrivate carries it (RFC 7845 section 5.1).
struct OpusHead {
    let channelCount: Int
    let preSkip: Int
    // Linear factor from the `Q7.8` dB output gain.
    let outputGain: Float
    let mappingFamily: Int

    init(channelCount: Int) {
        self.channelCount = channelCount
        preSkip = 0
        outputGain = 1
        mappingFamily = 0
    }

    init(_ data: Data) throws(MediaImportError) {
        let bytes = [UInt8](data)
        guard bytes.count >= 19, bytes[0..<8].elementsEqual("OpusHead".utf8), bytes[8] >> 4 == 0 else {
            throw .undecodable
        }
        channelCount = Int(bytes[9])
        preSkip = Int(bytes[10]) | Int(bytes[11]) << 8
        let gain = Int16(bitPattern: UInt16(bytes[16]) | UInt16(bytes[17]) << 8)
        outputGain = powf(10, Float(gain) / (20 * 256))
        mappingFamily = Int(bytes[18])
        guard channelCount > 0, mappingFamily != 0 || channelCount <= 2 else { throw .undecodable }
    }

    // Frames at 48 kHz in one packet, from its TOC byte and frame count code (RFC 6716 section 3.1).
    static func frameCount(of packet: Data) -> Int? {
        guard let toc = packet.first else { return nil }
        let config = Int(toc >> 3)
        let perFrame = switch config {
        case 0..<12: [480, 960, 1_920, 2_880][config % 4]
        case 12..<16: [480, 960][config % 2]
        default: [120, 240, 480, 960][config % 4]
        }
        let frames: Int
        switch toc & 3 {
        case 0: frames = 1
        case 1, 2: frames = 2
        default:
            guard packet.count > 1 else { return nil }
            frames = Int(packet[packet.startIndex + 1] & 0x3F)
        }
        let total = frames * perFrame
        return total > 0 && total <= 5_760 ? total : nil
    }
}

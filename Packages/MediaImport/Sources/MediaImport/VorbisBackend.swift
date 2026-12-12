import CVorbis
import Foundation

// Vorbis through libvorbis's synthesis API, fed raw packets with no Ogg pages around them.
final class VorbisBackend: AudioBackend {
    private(set) var sampleRate = 0
    private(set) var channelCount = 0
    // libvorbis's DSP state points at the info and the block at the DSP state, so all four keep fixed addresses.
    private let info = UnsafeMutablePointer<vorbis_info>.allocate(capacity: 1)
    private let comment = UnsafeMutablePointer<vorbis_comment>.allocate(capacity: 1)
    private let dsp = UnsafeMutablePointer<vorbis_dsp_state>.allocate(capacity: 1)
    private let block = UnsafeMutablePointer<vorbis_block>.allocate(capacity: 1)
    private var synthesisReady = false
    private var packetNumber: Int64 = 3

    init(headers: Data?) throws(MediaImportError) {
        vorbis_info_init(info)
        vorbis_comment_init(comment)
        guard let packets = headers.flatMap(Self.unlace), packets.count == 3 else { throw .undecodable }
        for (number, packet) in packets.enumerated() {
            let status = Self.withPacket(packet, number: Int64(number)) { vorbis_synthesis_headerin(info, comment, $0) }
            guard status == 0 else { throw .undecodable }
        }
        sampleRate = info.pointee.rate
        channelCount = Int(info.pointee.channels)
        guard vorbis_synthesis_init(dsp, info) == 0 else { throw .undecodable }
        vorbis_block_init(dsp, block)
        synthesisReady = true
    }

    deinit {
        if synthesisReady {
            vorbis_block_clear(block)
            vorbis_dsp_clear(dsp)
        }
        vorbis_comment_clear(comment)
        vorbis_info_clear(info)
        for pointer in [UnsafeMutableRawPointer(info), UnsafeMutableRawPointer(comment), UnsafeMutableRawPointer(dsp),
                        UnsafeMutableRawPointer(block)] { pointer.deallocate() }
    }

    func decode(_ packet: Data) throws(MediaImportError) -> (samples: [Float], droppedFrames: Int) {
        let status = Self.withPacket(packet, number: packetNumber) { vorbis_synthesis(block, $0) }
        packetNumber += 1
        guard status == 0, vorbis_synthesis_blockin(dsp, block) == 0 else { throw .undecodable }
        var samples: [Float] = []
        var channels: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>?
        while case let frames = Int(vorbis_synthesis_pcmout(dsp, &channels)), frames > 0, let channels {
            let start = samples.count
            samples.append(contentsOf: repeatElement(0, count: frames * channelCount))
            for channel in 0..<channelCount {
                guard let source = channels[channel] else { throw .undecodable }
                for frame in 0..<frames { samples[start + frame * channelCount + channel] = source[frame] }
            }
            vorbis_synthesis_read(dsp, Int32(frames))
        }
        return (samples, 0)
    }

    private static func withPacket(_ data: Data, number: Int64, _ body: (UnsafeMutablePointer<ogg_packet>) -> Int32) -> Int32 {
        var bytes = [UInt8](data)
        return bytes.withUnsafeMutableBufferPointer { buffer in
            var packet = ogg_packet(packet: buffer.baseAddress, bytes: buffer.count, b_o_s: number == 0 ? 1 : 0, e_o_s: 0,
                                    granulepos: -1, packetno: number)
            return body(&packet)
        }
    }

    // Matroska stores the three Vorbis headers in Xiph lacing: the packet count less one, the sizes of all but the
    // last packet as runs of bytes summed until one is below 255, then the packets.
    private static func unlace(_ data: Data) -> [Data]? {
        let bytes = [UInt8](data)
        guard let count = bytes.first.map({ Int($0) + 1 }) else { return nil }
        var offset = 1
        var sizes: [Int] = []
        for _ in 0..<(count - 1) {
            var size = 0
            while true {
                guard offset < bytes.count else { return nil }
                let byte = Int(bytes[offset])
                offset += 1
                size += byte
                if byte < 255 { break }
            }
            sizes.append(size)
        }
        let last = bytes.count - offset - sizes.reduce(0, +)
        guard last >= 0 else { return nil }
        sizes.append(last)
        return sizes.map { size in
            defer { offset += size }
            return Data(bytes[offset..<(offset + size)])
        }
    }
}

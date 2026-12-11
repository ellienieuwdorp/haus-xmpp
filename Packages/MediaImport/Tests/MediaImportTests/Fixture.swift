import CoreMedia
import CoreVideo
import Foundation

// A committed stream from make_fixtures.py: packets in an IVF file with millisecond timestamps, and the track's
// CodecPrivate in a sibling file when it has one.
struct Fixture {
    struct Packet {
        let data: Data
        let time: CMTime
    }

    let packets: [Packet]
    let codecPrivate: Data?

    init(_ name: String, codecPrivate privateName: String? = nil) throws {
        let ivf = try Data(contentsOf: try Self.url(name))
        codecPrivate = try privateName.map { try Data(contentsOf: try Self.url($0)) }
        var packets: [Packet] = []
        var offset = 32
        while offset + 12 <= ivf.count {
            let size = Int(Self.integer(ivf, at: offset, bytes: 4))
            let time = Int64(bitPattern: Self.integer(ivf, at: offset + 4, bytes: 8))
            packets.append(Packet(data: ivf.subdata(in: (offset + 12)..<(offset + 12 + size)),
                                  time: CMTime(value: time, timescale: 1_000)))
            offset += 12 + size
        }
        self.packets = packets
    }

    private static func url(_ name: String) throws -> URL {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return url
    }

    private static func integer(_ data: Data, at offset: Int, bytes: Int) -> UInt64 {
        (0..<bytes).reduce(0) { $0 | UInt64(data[data.startIndex + offset + $1]) << (8 * $1) }
    }
}

// Reads samples of a 4:2:0 biplanar buffer, shifting 10-bit formats' samples down from their high bits.
struct Pixels {
    let buffer: CVPixelBuffer

    var isTenBit: Bool {
        [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange]
            .contains(CVPixelBufferGetPixelFormatType(buffer))
    }

    func luma(x: Int, y: Int) -> Int { sample(plane: 0, index: x, row: y) }
    func cb(x: Int, y: Int) -> Int { sample(plane: 1, index: 2 * x, row: y) }
    func cr(x: Int, y: Int) -> Int { sample(plane: 1, index: 2 * x + 1, row: y) }

    func attachment(_ key: CFString) -> String? {
        CVBufferCopyAttachment(buffer, key, nil) as? String
    }

    private func sample(plane: Int, index: Int, row: Int) -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return -1 }
        let line = base + row * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        return isTenBit ? Int(line.assumingMemoryBound(to: UInt16.self)[index] >> 6)
            : Int(line.assumingMemoryBound(to: UInt8.self)[index])
    }
}

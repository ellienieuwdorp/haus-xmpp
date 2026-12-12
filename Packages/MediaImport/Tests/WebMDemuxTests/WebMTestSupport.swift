import Foundation
import Testing
import WebMDemux

// The parts of a frame a test compares; WebMFrame itself is not Equatable.
struct FrameSummary: Equatable, CustomStringConvertible {
    let track: UInt64
    let timestamp: Int64
    let duration: Int64?
    let isKeyframe: Bool
    let discardPadding: Int64?
    let data: Data

    init(_ frame: WebMFrame) {
        track = frame.trackNumber
        timestamp = frame.timestamp
        duration = frame.duration
        isKeyframe = frame.isKeyframe
        discardPadding = frame.discardPadding
        data = frame.data
    }

    init(track: UInt64, timestamp: Int64, duration: Int64? = nil, isKeyframe: Bool = true, discardPadding: Int64? = nil, data: [UInt8]) {
        self.track = track
        self.timestamp = timestamp
        self.duration = duration
        self.isKeyframe = isKeyframe
        self.discardPadding = discardPadding
        self.data = Data(data)
    }

    var description: String {
        let duration = duration.map(String.init) ?? "-", padding = discardPadding.map(String.init) ?? "-"
        return "track \(track) at \(timestamp) for \(duration) key \(isKeyframe) pad \(padding) \(data.count) bytes"
    }
}

func fixture(_ name: String) throws -> URL {
    try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
}

// Bounded, so a reader that never ends fails the test instead of hanging it.
func readAll(_ reader: WebMReader) throws -> [FrameSummary] {
    var frames: [FrameSummary] = []
    for _ in 0..<100_000 {
        guard let frame = try reader.nextFrame() else { return frames }
        frames.append(FrameSummary(frame))
    }
    Issue.record("the reader did not end")
    return frames
}

@discardableResult
func withFile<T>(_ bytes: [UInt8], _ body: (URL) throws -> T) throws -> T {
    let url = FileManager.default.temporaryDirectory.appending(path: "webm-\(UUID()).webm")
    try Data(bytes).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try body(url)
}

// Builds EBML by hand. Sizes always take the 8-byte form, which every reader must accept.
enum EBML {
    static let unknownSize: [UInt8] = [0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]

    static func element(_ id: UInt32, _ body: [UInt8]) -> [UInt8] {
        idBytes(id) + size(body.count) + body
    }

    static func element(_ id: UInt32, _ children: [[UInt8]]) -> [UInt8] {
        element(id, children.flatMap(\.self))
    }

    static func unknownSize(_ id: UInt32, _ children: [[UInt8]]) -> [UInt8] {
        idBytes(id) + unknownSize + children.flatMap(\.self)
    }

    static func uint(_ id: UInt32, _ value: UInt64) -> [UInt8] {
        element(id, withUnsafeBytes(of: value.bigEndian, Array.init))
    }

    static func string(_ id: UInt32, _ value: String) -> [UInt8] {
        element(id, Array(value.utf8))
    }

    static func size(_ count: Int) -> [UInt8] {
        [0x01] + withUnsafeBytes(of: UInt64(count).bigEndian, Array.init).dropFirst()
    }

    static func idBytes(_ id: UInt32) -> [UInt8] {
        Array(withUnsafeBytes(of: id.bigEndian, Array.init).drop { $0 == 0 })
    }

    static func header(docType: String = "webm") -> [UInt8] {
        element(0x1A45_DFA3, string(0x4282, docType))
    }

    static func info(timestampScale: UInt64 = 1_000_000) -> [UInt8] {
        element(0x1549_A966, uint(0x2A_D7B1, timestampScale))
    }

    static func track(_ number: UInt64, type: UInt64 = 2, codec: String = "A_OPUS", extra: [[UInt8]] = []) -> [UInt8] {
        element(0xAE, [uint(0xD7, number), uint(0x83, type), string(0x86, codec)] + extra)
    }

    static func tracks(_ entries: [UInt8]...) -> [UInt8] {
        element(0x1654_AE6B, entries)
    }

    static func cluster(timestamp: UInt64, _ children: [UInt8]...) -> [UInt8] {
        element(0x1F43_B675, [uint(0xE7, timestamp)] + children)
    }

    static func simpleBlock(track: UInt8, timestamp: Int16, flags: UInt8 = 0x80, _ payload: [UInt8]) -> [UInt8] {
        element(0xA3, blockBody(track: track, timestamp: timestamp, flags: flags, payload))
    }

    static func blockBody(track: UInt8, timestamp: Int16, flags: UInt8, _ payload: [UInt8]) -> [UInt8] {
        let time = UInt16(bitPattern: timestamp)
        return [0x80 | track, UInt8(time >> 8), UInt8(time & 0xFF), flags] + payload
    }

    // A file with one Opus track numbered 1, a Segment of unknown size and the given Clusters.
    static func file(timestampScale: UInt64 = 1_000_000, clusters: [UInt8]...) -> [UInt8] {
        header() + unknownSize(0x1853_8067, [info(timestampScale: timestampScale), tracks(track(1))] + clusters)
    }
}

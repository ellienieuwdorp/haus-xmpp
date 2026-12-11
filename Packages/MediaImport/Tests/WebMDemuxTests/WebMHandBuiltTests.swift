import Foundation
import Testing
import WebMDemux

// Files built byte by byte, for layouts ffmpeg does not write and for hostile input.
@Suite struct WebMHandBuiltTests {
    // TimestampScale 100 µs; EBML, fixed and Xiph lacing; a BlockGroup with ReferenceBlock, BlockDuration and
    // DiscardPadding; Void, CRC-32 and unknown elements; blocks of an unlisted track and of a compressed text track.
    @Test func blockLayoutsTimesAndSkippedElements() throws {
        let compressedText = EBML.track(3, type: 17, codec: "S_TEXT/UTF8", extra: [EBML.element(0x6D80, [UInt8]())])
        let pcm = EBML.track(2, codec: "A_PCM/INT/LIT", extra: [EBML.uint(0x23_E383, 2_000_000)])
        let crc = EBML.element(0xBF, [0, 0, 0, 0])
        let void = EBML.element(0xEC, [UInt8](repeating: 0, count: 5))
        let unknownElement = EBML.element(0x2E_7E7E, [1, 2, 3])
        let ebmlLaced = EBML.simpleBlock(track: 1, timestamp: -50, flags: 0x86, [2, 0x83, 0xC1] + bytes(10, 3) + bytes(20, 5) + bytes(30, 2))
        let fixedLaced = EBML.simpleBlock(track: 2, timestamp: 0, flags: 0x84, [1] + bytes(40, 4) + bytes(50, 4))
        let group = EBML.element(0xA0, [
            EBML.element(0xA1, EBML.blockBody(track: 1, timestamp: 10, flags: 0, bytes(60, 6))),
            EBML.element(0xFB, [0xF6]),
            EBML.uint(0x9B, 20),
            EBML.element(0x75A2, [0xFE, 0x0C]),
        ])
        let xiphLaced = EBML.simpleBlock(track: 1, timestamp: 0, flags: 0x82, [1, 255, 45] + bytes(70, 300) + bytes(80, 1))
        let file = EBML.header(docType: "matroska") + EBML.unknownSize(0x1853_8067, [
            EBML.info(timestampScale: 100_000), void, EBML.tracks(EBML.track(1), pcm, compressedText), unknownElement,
            EBML.cluster(
                timestamp: 1000, crc, ebmlLaced, fixedLaced, group, void, unknownElement,
                EBML.simpleBlock(track: 9, timestamp: 0, [1]), EBML.simpleBlock(track: 3, timestamp: 0, [1])
            ),
            EBML.unknownSize(0x1F43_B675, [EBML.uint(0xE7, 2000), xiphLaced]),
        ])

        let (tracks, frames, scanned) = try withFile(file) { url in
            let reader = try WebMReader(url: url)
            return try (reader.tracks, readAll(reader), reader.scanDuration())
        }
        #expect(tracks.map(\.number) == [1, 2, 3])
        #expect(tracks.map(\.kind) == [.audio, .audio, .other])
        #expect(frames == [
            FrameSummary(track: 1, timestamp: 95_000_000, data: bytes(10, 3)),
            FrameSummary(track: 1, timestamp: 95_000_000, data: bytes(20, 5)),
            FrameSummary(track: 1, timestamp: 95_000_000, data: bytes(30, 2)),
            FrameSummary(track: 2, timestamp: 100_000_000, duration: 2_000_000, data: bytes(40, 4)),
            FrameSummary(track: 2, timestamp: 102_000_000, duration: 2_000_000, data: bytes(50, 4)),
            FrameSummary(track: 1, timestamp: 101_000_000, duration: 2_000_000, isKeyframe: false, discardPadding: -500, data: bytes(60, 6)),
            FrameSummary(track: 1, timestamp: 200_000_000, data: bytes(70, 300)),
            FrameSummary(track: 1, timestamp: 200_000_000, data: bytes(80, 1)),
        ])
        #expect(scanned == 200_000_000)
    }

    enum Outcome: Sendable {
        case openFails(WebMError)
        case readFails(WebMError)
        // scanDuration reads lace headers but does not split frames, so it still succeeds.
        case splitFails(WebMError)
        case ends(frames: Int)
    }

    static let hostile: [(String, [UInt8], Outcome)] = {
        let segment = { (children: [[UInt8]]) in EBML.header() + EBML.unknownSize(0x1853_8067, children) }
        let inCluster = { (children: [UInt8]) in EBML.file(clusters: EBML.cluster(timestamp: 0, children)) }
        let opus = EBML.tracks(EBML.track(1))
        let block = EBML.simpleBlock(track: 1, timestamp: 0, [1, 2, 3])
        let hugeSize: [UInt8] = [0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE]
        let compressed = EBML.track(1, extra: [EBML.element(0x6D80, [UInt8]())])
        let overrunningBlock = EBML.element(0x1F43_B675, EBML.uint(0xE7, 0) + EBML.idBytes(0xA3) + EBML.size(40))
            + block + [UInt8](repeating: 0xEC, count: 40)
        var nestedGroups = EBML.element(0xA0, [UInt8]())
        for _ in 0..<2000 { nestedGroups = EBML.element(0xA0, nestedGroups) }
        let nestedClusters = (0..<2000).flatMap { _ in EBML.idBytes(0x1F43_B675) + EBML.unknownSize }
        return [
            ("an empty file", [], .openFails(.notWebM)),
            ("an MP4 header", Array("\0\0\0\u{18}ftypmp42".utf8), .openFails(.notWebM)),
            ("a cut EBML header", [0x1A, 0x45, 0xDF], .openFails(.notWebM)),
            ("another DocType", EBML.header(docType: "mp4") + EBML.unknownSize(0x1853_8067, [opus]), .openFails(.notWebM)),
            ("no Segment", EBML.header() + EBML.element(0xEC, [0]), .openFails(.notWebM)),
            ("a zero-length varint", segment([[0x00, 0x81, 0x00]]), .openFails(.malformed)),
            ("Tracks claiming 2^56 bytes", segment([EBML.idBytes(0x1654_AE6B) + hugeSize]), .openFails(.truncated)),
            ("Tracks of unknown size", segment([EBML.unknownSize(0x1654_AE6B, [EBML.track(1)])]), .openFails(.malformed)),
            ("a child overrunning its parent", segment([EBML.element(0x1654_AE6B, EBML.idBytes(0xAE) + EBML.size(100))]), .openFails(.malformed)),
            ("track number 0", segment([EBML.tracks(EBML.track(0))]), .openFails(.malformed)),
            ("a compressed audio track", segment([EBML.tracks(compressed)]), .openFails(.unsupported("ContentEncoding on track 1"))),
            ("Tracks after a Cluster", segment([EBML.cluster(timestamp: 0, block), opus]), .openFails(.unsupported("Tracks after the first Cluster"))),
            ("a block claiming 2^56 bytes", inCluster(block + EBML.idBytes(0xA3) + hugeSize), .ends(frames: 1)),
            ("a block overrunning its Cluster", EBML.file(clusters: overrunningBlock), .readFails(.malformed)),
            ("a block before the Cluster Timestamp", EBML.file(clusters: EBML.element(0x1F43_B675, block)), .readFails(.malformed)),
            ("a block too short for its header", inCluster(EBML.element(0xA3, [0x81, 0])), .readFails(.malformed)),
            ("Xiph lace sizes past the block", inCluster(EBML.simpleBlock(track: 1, timestamp: 0, flags: 0x82, [1, 255, 255, 9, 1])), .splitFails(.malformed)),
            ("fixed lacing that does not divide", inCluster(EBML.simpleBlock(track: 1, timestamp: 0, flags: 0x84, [1, 1, 2, 3])), .splitFails(.malformed)),
            ("a timestamp past Int64", EBML.file(timestampScale: 1 << 62, clusters: EBML.cluster(timestamp: 4, block)), .readFails(.malformed)),
            ("2000 nested BlockGroups", inCluster(nestedGroups + block), .ends(frames: 1)),
            ("2000 nested unknown-size Clusters", EBML.file(clusters: nestedClusters + EBML.uint(0xE7, 0) + block), .ends(frames: 1)),
        ]
    }()

    @Test(arguments: hostile)
    func hostileInputFailsOrEndsCleanly(name: String, file: [UInt8], outcome: Outcome) throws {
        try withFile(file) { url in
            switch outcome {
            case .openFails(let error):
                #expect(throws: error, "\(name)") { try WebMReader(url: url) }
            case .readFails(let error):
                let reader = try WebMReader(url: url)
                #expect(throws: error, "\(name)") { try readAll(reader) }
                #expect(throws: error, "\(name)") { try reader.scanDuration() }
            case .splitFails(let error):
                let reader = try WebMReader(url: url)
                #expect(throws: error, "\(name)") { try readAll(reader) }
                #expect(try reader.scanDuration() == 0, "\(name)")
            case .ends(let count):
                let reader = try WebMReader(url: url)
                #expect(try readAll(reader).count == count, "\(name)")
                #expect(try reader.scanDuration() != nil, "\(name)")
            }
        }
    }
}

private func bytes(_ start: UInt8, _ count: Int) -> [UInt8] {
    (0..<count).map { start &+ UInt8(truncatingIfNeeded: $0) }
}

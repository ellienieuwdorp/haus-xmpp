import Foundation

enum Lacing: UInt8 {
    case unlaced = 0, xiph = 1, fixed = 2, ebml = 3
}

// A Block or SimpleBlock with its times in nanoseconds; `payload` starts at the lace header, if any.
struct Block {
    let track: UInt64
    let timestamp: Int64
    let duration: Int64?
    let isKeyframe: Bool
    let discardPadding: Int64?
    let lacing: Lacing
    let payload: Range<Int>
}

// Walks the Clusters of one Segment in file order without copying block payloads. A Cluster of unknown size ends at
// the first element that cannot be its child. An element that runs past the end of the file ends the walk, so a
// recording cut off mid-write yields every block before the cut.
struct ClusterWalker {
    private static let clusterChildren: Set<UInt32> = [
        ElementID.timestamp, ElementID.silentTracks, ElementID.position, ElementID.prevSize, ElementID.simpleBlock,
        ElementID.blockGroup, ElementID.encryptedBlock, ElementID.void, ElementID.crc32,
    ]

    private struct Cluster {
        // nil while the Cluster's size is unknown.
        let end: Int?
        var timestamp: Int64?
    }

    let reader: EBMLReader
    let timestampScale: Int64
    let segmentEnd: Int
    private var position: Int
    private var cluster: Cluster?
    private var isFinished = false

    init(header: SegmentHeader) {
        reader = header.reader
        timestampScale = header.timestampScale
        segmentEnd = header.segmentEnd
        position = header.firstCluster
    }

    // An error ends the walk.
    mutating func next() throws -> Block? {
        do {
            return try walk()
        } catch {
            isFinished = true
            throw error
        }
    }

    private mutating func walk() throws -> Block? {
        while !isFinished {
            if let end = cluster?.end, position >= end { cluster = nil }
            guard position < segmentEnd, let element = try reader.header(at: position, limit: reader.count) else { break }
            if cluster?.end == nil, cluster != nil, !Self.clusterChildren.contains(element.id) { cluster = nil }
            if cluster == nil {
                try enterOrSkip(element)
                continue
            }
            let end = try element.end()
            guard end <= reader.count else { break }
            guard end <= (cluster?.end ?? segmentEnd) else { throw WebMError.malformed }
            position = end
            switch element.id {
            case ElementID.timestamp:
                let timestamp = try scaled(reader.unsigned(element))
                cluster?.timestamp = timestamp
            case ElementID.simpleBlock:
                return try block(element, duration: nil, hasReference: nil, discardPadding: nil)
            case ElementID.blockGroup:
                if let group = try blockGroup(element) { return group }
            default:
                break
            }
        }
        isFinished = true
        return nil
    }

    private mutating func enterOrSkip(_ element: ElementHeader) throws {
        switch element.id {
        case ElementID.cluster:
            cluster = Cluster(end: element.size.map { min(element.dataStart + $0, segmentEnd) }, timestamp: nil)
            position = element.dataStart
        case ElementID.ebml, ElementID.segment:
            isFinished = true
        default:
            position = try element.end()
        }
    }

    private func blockGroup(_ group: ElementHeader) throws -> Block? {
        var block: ElementHeader?
        var duration: UInt64?, discardPadding: Int64?
        var hasReference = false
        try reader.forEachChild(of: group) { child in
            switch child.id {
            case ElementID.block: block = child
            case ElementID.blockDuration: duration = try reader.unsigned(child)
            case ElementID.referenceBlock: hasReference = true
            case ElementID.discardPadding: discardPadding = try reader.signed(child)
            default: break
            }
        }
        guard let block else { return nil }
        return try self.block(block, duration: duration.map { try scaled($0) }, hasReference: hasReference, discardPadding: discardPadding)
    }

    // `hasReference` is nil for a SimpleBlock, whose flags carry the keyframe bit.
    private func block(_ element: ElementHeader, duration: Int64?, hasReference: Bool?, discardPadding: Int64?) throws -> Block {
        let end = try element.end()
        guard let track = try reader.variableInteger(at: element.dataStart, limit: end, maxLength: 8), !track.isAllOnes,
              end - element.dataStart - track.length >= 3
        else { throw WebMError.malformed }
        let headerStart = element.dataStart + track.length
        let relative = Int16(bitPattern: UInt16(reader.byte(at: headerStart)) << 8 | UInt16(reader.byte(at: headerStart + 1)))
        let flags = reader.byte(at: headerStart + 2)
        guard let clusterTimestamp = cluster?.timestamp else { throw WebMError.malformed }
        let (timestamp, overflow) = clusterTimestamp.addingReportingOverflow(try scaled(Int64(relative)))
        guard !overflow else { throw WebMError.malformed }
        return Block(
            track: track.value,
            timestamp: timestamp,
            duration: duration,
            isKeyframe: hasReference.map { !$0 } ?? (flags & 0x80 != 0),
            discardPadding: discardPadding,
            lacing: Lacing(rawValue: (flags >> 1) & 0x03) ?? .unlaced,
            payload: (headerStart + 3)..<end
        )
    }

    private func scaled(_ ticks: UInt64) throws -> Int64 {
        guard ticks <= UInt64(Int64.max) else { throw WebMError.malformed }
        return try scaled(Int64(ticks))
    }

    private func scaled(_ ticks: Int64) throws -> Int64 {
        let (value, overflow) = ticks.multipliedReportingOverflow(by: timestampScale)
        guard !overflow else { throw WebMError.malformed }
        return value
    }
}

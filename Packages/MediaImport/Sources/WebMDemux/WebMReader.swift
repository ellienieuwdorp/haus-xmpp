import Foundation

/// One compressed frame, in nanoseconds. A laced block gives one frame per lace.
///
/// A laced frame after the first is placed at the block's time plus the track's DefaultDuration for each frame
/// before it; without a DefaultDuration it carries the block's time and no duration. `discardPadding` belongs to the
/// last frame of its block.
public struct WebMFrame: Sendable {
    public let trackNumber: UInt64
    public let timestamp: Int64
    public let duration: Int64?
    public let isKeyframe: Bool
    public let discardPadding: Int64?
    public let data: Data
}

/// Reads a WebM or Matroska file's tracks and its frames in file order, from the first Segment only.
///
/// The file is memory-mapped, not read onto the heap; it must not shrink while the reader is alive. Frames of
/// tracks that the Tracks element does not list, and of `other` tracks with a ContentEncoding, are skipped. A file
/// that ends inside a Cluster ends after the last whole block.
public final class WebMReader {
    // The largest block copied out, so a hostile size cannot exhaust an extension's memory.
    static let maxBlockLength = 32 << 20

    public let tracks: [WebMTrack]
    /// Info.Duration in nanoseconds, when the file states one.
    public let duration: Int64?

    private let header: SegmentHeader
    private let tracksByNumber: [UInt64: WebMTrack]
    private var walker: ClusterWalker
    // Reversed, so the next frame is the last element.
    private var pending: [WebMFrame] = []

    /// Throws `WebMError.notWebM` for a file without a `webm` or `matroska` EBML header, and the file system's error
    /// when the file cannot be opened.
    public init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let header = try SegmentHeader(data: data)
        self.header = header
        tracks = header.tracks
        duration = header.duration.flatMap { value in
            let nanoseconds = value * Double(header.timestampScale)
            return nanoseconds >= 0 && nanoseconds < 0x1p63 ? Int64(nanoseconds) : nil
        }
        tracksByNumber = Dictionary(uniqueKeysWithValues: header.tracks.lazy
            .filter { !header.encodedTracks.contains($0.number) }
            .map { ($0.number, $0) })
        walker = ClusterWalker(header: header)
    }

    /// The next frame in file order, or nil after the last one.
    public func nextFrame() throws -> WebMFrame? {
        while pending.isEmpty {
            guard let block = try walker.next() else { return nil }
            guard let track = tracksByNumber[block.track] else { continue }
            guard block.payload.count <= Self.maxBlockLength else {
                throw WebMError.unsupported("a block larger than \(Self.maxBlockLength) bytes")
            }
            pending = try frames(of: block, track: track).reversed()
        }
        return pending.popLast()
    }

    /// The latest frame end in the file, found by walking every Cluster without copying frames, or nil when the file
    /// has no frames. A frame without a known duration ends at its timestamp. Does not move `nextFrame`.
    public func scanDuration() throws -> Int64? {
        var scan = ClusterWalker(header: header)
        var latest: Int64?
        while let block = try scan.next() {
            guard let track = tracksByNumber[block.track] else { continue }
            let count = header.reader.frameCount(block)
            let blockDuration = count == 1 ? block.duration : nil
            let length = blockDuration.map { ($0, false) }
                ?? track.defaultDuration.map { Int64($0).multipliedReportingOverflow(by: Int64(count)) }
                ?? (0, false)
            let end = block.timestamp.addingReportingOverflow(max(0, length.0))
            guard !length.1, !end.overflow else { throw WebMError.malformed }
            latest = max(latest ?? end.partialValue, end.partialValue)
        }
        return latest
    }

    private func frames(of block: Block, track: WebMTrack) throws -> [WebMFrame] {
        let ranges = try header.reader.frameRanges(block)
        let frameDuration = track.defaultDuration.map(Int64.init)
        var frames: [WebMFrame] = []
        frames.reserveCapacity(ranges.count)
        for (index, range) in ranges.enumerated() {
            let offset = (frameDuration ?? 0).multipliedReportingOverflow(by: Int64(index))
            let timestamp = block.timestamp.addingReportingOverflow(offset.partialValue)
            guard !offset.overflow, !timestamp.overflow else { throw WebMError.malformed }
            let isLast = index == ranges.count - 1
            frames.append(WebMFrame(
                trackNumber: block.track,
                timestamp: timestamp.partialValue,
                duration: ranges.count == 1 ? block.duration ?? frameDuration : frameDuration,
                isKeyframe: block.isKeyframe,
                discardPadding: isLast ? block.discardPadding : nil,
                data: header.reader.copy(range)
            ))
        }
        return frames
    }
}

import CoreMedia
import CoreVideo
import Foundation
import WebMDemux

/// A WebM or Matroska file read far enough to plan its conversion: its tracks are chosen, both codecs have decoders
/// and the first picture decoded.
///
/// The file is memory-mapped while it is read, so it must be one the caller owns and never shrinks.
public struct WebMSource: Sendable {
    public let url: URL
    /// The size the converted copy is written at: the display size, its short edge at most `maximumShortEdge`.
    public let width: Int
    public let height: Int
    /// The decoded picture size, which sets the decoder's memory use.
    public let codedWidth: Int
    public let codedHeight: Int
    /// From the track's DefaultDuration, else from the first frames' spacing; nil when neither tells.
    public let frameRate: Double?
    /// From the first video frame to the file's end, from its Duration or a walk of its Clusters.
    public let seconds: Double?
    public let hasAudio: Bool
    /// Deeper than 8 bits, which the copy keeps as HEVC Main 10.
    public let isHighBitDepth: Bool

    /// About the most memory decoding this source takes, in bytes, from the decoded picture size: what conversion adds
    /// to encoding the copy, whose cost is fixed by the copy's size and is the same as for any other video.
    public var decodingFootprint: Int {
        // Measured peak footprint per decoded pixel, decoding and copying 1080p and 2160p streams on four threads
        // (MediaImport README); the larger of the two sizes' figures.
        let bytesPerPixel = switch (videoCodec, isHighBitDepth) {
        case (.vp8, _): 13
        case (.vp9, false): 18
        case (.vp9, true): 30
        case (.av1, false): 23
        case (.av1, true): 45
        }
        return codedWidth * codedHeight * bytesPerPixel
    }

    /// The most the converted copy needs: VideoSizePlan sends no larger rung or faster rate.
    public static let maximumShortEdge = 1080
    public static let maximumFrameRate = 60.0

    let video: WebMTrack
    let videoCodec: VideoCodec
    let audio: WebMTrack?
    let audioCodec: AudioCodec?
    let colour: VideoColour
    // Nanoseconds; the copy starts here.
    let start: Int64
    // The whole file's bits a second, audio included; nil when its length is unknown.
    let bitRate: Int?

    /// Throws `MediaImportError.unsupportedCodec` or `.noVideoTrack` for a file that is better sent as it is,
    /// `WebMError` for one that is not WebM or is damaged, and `.undecodable` when no picture comes out.
    public init(url: URL) throws {
        let reader = try WebMReader(url: url)
        guard let video = Self.pick(.video, in: reader.tracks), let pixels = video.video else {
            throw MediaImportError.noVideoTrack
        }
        videoCodec = try VideoCodec(codecID: video.codecID)
        let audio = Self.pick(.audio, in: reader.tracks)
        audioCodec = try audio.map { (track) throws(MediaImportError) in try AudioCodec(codecID: track.codecID) }
        self.url = url
        self.video = video
        self.audio = audio
        hasAudio = audio != nil

        let probe = try Self.probe(reader, track: video, codec: videoCodec)
        start = probe.start
        colour = probe.colour
        codedWidth = probe.width
        codedHeight = probe.height
        isHighBitDepth = probe.isHighBitDepth
        frameRate = video.defaultDuration.flatMap { $0 > 0 ? 1e9 / Double($0) : nil } ?? probe.frameRate

        let size = Self.outputSize(width: probe.width, height: probe.height, displayWidth: pixels.displayWidth,
                                   displayHeight: pixels.displayHeight)
        width = size.width
        height = size.height

        let end = try reader.duration ?? reader.scanDuration()
        seconds = end.flatMap { $0 > probe.start ? Double($0 - probe.start) / 1e9 : nil }
        let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        bitRate = if let bytes, let seconds { Int(Double(bytes) * 8 / seconds) } else { nil }
    }

    // The first enabled track of the kind, the default one if any is.
    private static func pick(_ kind: WebMTrack.Kind, in tracks: [WebMTrack]) -> WebMTrack? {
        let enabled = tracks.filter { $0.kind == kind && $0.isEnabled }
        return enabled.first(where: \.isDefault) ?? enabled.first
    }

    private struct Probe {
        let start: Int64
        let width: Int
        let height: Int
        let isHighBitDepth: Bool
        let colour: VideoColour
        let frameRate: Double?
    }

    // Reads until the first picture comes out and a few frames' spacing is known; both sit at the file's start.
    private static func probe(_ reader: WebMReader, track: WebMTrack, codec: VideoCodec) throws -> Probe {
        let decoder = try VideoDecoder(codec: codec, codecPrivate: track.codecPrivate,
                                       containerColour: VideoColour(track.video?.colour), threading: .single)
        var times: [Int64] = []
        var picture: DecodedVideoFrame?
        for _ in 0..<4_096 {
            guard let frame = try reader.nextFrame() else { break }
            guard frame.trackNumber == track.number else { continue }
            times.append(frame.timestamp)
            if picture == nil {
                picture = try decoder.decode(frame.data, presentationTime: .zero).first
            }
            if picture != nil, times.count >= 16 { break }
        }
        if picture == nil { picture = try decoder.drain().first }
        guard let picture, let start = times.first else { throw MediaImportError.undecodable }
        let buffer = picture.pixelBuffer
        let format = CVPixelBufferGetPixelFormatType(buffer)
        return Probe(
            start: start, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
            isHighBitDepth: format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            colour: picture.colour, frameRate: frameRate(times))
    }

    // The median spacing, which a dropped or doubled frame does not move.
    private static func frameRate(_ times: [Int64]) -> Double? {
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }.filter { $0 > 0 }.sorted()
        guard !gaps.isEmpty else { return nil }
        return 1e9 / Double(gaps[gaps.count / 2])
    }

    // DisplayWidth and DisplayHeight give the aspect ratio whatever their unit; the picture keeps its height.
    static func outputSize(width: Int, height: Int, displayWidth: UInt64?,
                           displayHeight: UInt64?) -> (width: Int, height: Int) {
        var shownWidth = Double(width)
        let shownHeight = Double(height)
        if let displayWidth, let displayHeight, displayWidth > 0, displayHeight > 0 {
            shownWidth = shownHeight * Double(displayWidth) / Double(displayHeight)
        }
        let scale = min(1, Double(maximumShortEdge) / min(shownWidth, shownHeight))
        return (even(shownWidth * scale), even(shownHeight * scale))
    }

    private static func even(_ value: Double) -> Int { max(2, Int((value / 2).rounded()) * 2) }
}

extension VideoColour {
    init?(_ colour: WebMTrack.Colour?) {
        guard let colour else { return nil }
        // Matroska's Range: 1 is broadcast, 2 full; 0 and 3 leave it to the stream.
        let range: Bool? = switch colour.range { case 1: false; case 2: true; default: nil }
        self.init(primaries: colour.primaries.map(Int.init), transfer: colour.transferCharacteristics.map(Int.init),
                  matrix: colour.matrixCoefficients.map(Int.init), fullRange: range)
    }
}

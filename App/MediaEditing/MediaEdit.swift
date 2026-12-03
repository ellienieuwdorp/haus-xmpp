import CoreGraphics
import CoreMedia
import Foundation

// A photo edit, applied in one order: the upright image turns clockwise by quarter turns, the crop cuts the turned
// image, and the drawing, at any pixel size, covers the cropped result exactly. The crop is normalised with its origin
// at the top left, so it holds at any decode size.
struct ImageEdit: Equatable, Sendable {
    static let fullFrame = CGRect(x: 0, y: 0, width: 1, height: 1)
    static let smallestCrop = 0.05

    var quarterTurns = 0
    var crop = fullFrame
    var drawing: CGImage?
    // The strokes in the upright display image's pixels, so a later session can change them.
    var strokes: Strokes?

    struct Strokes: Equatable, Sendable {
        let data: Data
        let space: CGSize
    }

    var isOriginal: Bool { quarterTurns % 4 == 0 && crop == Self.fullFrame && drawing == nil }

    // The crop turns with the image, so the same part of the picture stays selected.
    mutating func rotateClockwise() {
        quarterTurns = (quarterTurns + 1) % 4
        crop = CGRect(x: 1 - crop.maxY, y: crop.minX, width: crop.height, height: crop.width)
    }

    static func turnedSize(_ size: CGSize, quarterTurns: Int) -> CGSize {
        quarterTurns % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
    }

    func pixelRect(in turned: CGSize) -> CGRect {
        let bounds = CGRect(origin: .zero, size: turned)
        let rect = CGRect(x: crop.minX * turned.width, y: crop.minY * turned.height, width: crop.width * turned.width, height: crop.height * turned.height)
        let whole = rect.integral.intersection(bounds)
        guard !whole.isNull, whole.width >= 1, whole.height >= 1 else {
            return CGRect(x: min(max(0, rect.minX.rounded(.down)), max(0, turned.width - 1)),
                          y: min(max(0, rect.minY.rounded(.down)), max(0, turned.height - 1)), width: 1, height: 1)
        }
        return whole
    }

    // Maps a point of an upright image of `size` to the turned image, both with the origin at the top left.
    static func turn(_ quarterTurns: Int, size: CGSize) -> CGAffineTransform {
        switch (quarterTurns % 4 + 4) % 4 {
        case 1: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: size.height, ty: 0)
        case 2: CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: size.width, ty: size.height)
        case 3: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: size.width)
        default: .identity
        }
    }

    // Maps a point of the upright image of `size` into a canvas of `canvas` points that shows exactly the crop.
    func uprightToCrop(upright size: CGSize, canvas: CGSize) -> CGAffineTransform {
        let rect = cropRect(in: Self.turnedSize(size, quarterTurns: quarterTurns))
        return Self.turn(quarterTurns, size: size)
            .concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            .concatenating(CGAffineTransform(scaleX: canvas.width / max(rect.width, 1), y: canvas.height / max(rect.height, 1)))
    }

    func cropRect(in turned: CGSize) -> CGRect {
        CGRect(x: crop.minX * turned.width, y: crop.minY * turned.height, width: crop.width * turned.width, height: crop.height * turned.height)
    }
}

struct VideoTrim: Equatable, Sendable {
    enum End { case start, end }

    var range: CMTimeRange

    var start: Double { range.start.seconds }
    var end: Double { range.end.seconds }

    init(range: CMTimeRange) { self.range = range }

    init(start: Double, end: Double) {
        range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: max(start, end), preferredTimescale: 600))
    }

    static func first(_ seconds: Int) -> VideoTrim { VideoTrim(start: 0, end: Double(seconds)) }

    func keepingFirst(_ seconds: Int) -> VideoTrim { VideoTrim(start: start, end: min(end, start + Double(seconds))) }
}

enum MediaEdit: Equatable, Sendable {
    case image(ImageEdit)
    case video(VideoTrim)

    var image: ImageEdit? { if case .image(let edit) = self { edit } else { nil } }
    var trim: VideoTrim? { if case .video(let trim) = self { trim } else { nil } }
}

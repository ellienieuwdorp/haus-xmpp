import CoreGraphics
import CoreMedia
import Foundation

// Applied in one order: the upright image turns clockwise by quarter turns, mirrors, and turns behind the crop by the
// straightening angle; the drawing covers the cropped result exactly. The crop is normalised in the turned and mirrored
// image from its top left; with an angle, its corners are turned about its centre.
struct ImageEdit: Equatable, Sendable {
    static let fullFrame = CGRect(x: 0, y: 0, width: 1, height: 1)
    static let smallestCrop = 0.05
    static let steepest = 45.0

    var quarterTurns = 0
    var crop = fullFrame
    var drawing: CGImage?
    // The strokes in the upright display image's pixels, so a later session can change them.
    var strokes: Strokes?
    var mirrored = false
    // In degrees, clockwise.
    var straighten = 0.0

    struct Strokes: Equatable, Sendable {
        let data: Data
        let space: CGSize
    }

    var isOriginal: Bool { isUncut && drawing == nil }
    var isUncut: Bool { quarterTurns % 4 == 0 && !mirrored && straighten == 0 && crop == Self.fullFrame }

    // The crop turns with the image, so the same part of the picture stays selected. A mirrored picture turns the other
    // way before it is mirrored.
    mutating func rotateClockwise() {
        quarterTurns = (quarterTurns + (mirrored ? 3 : 1)) % 4
        crop = CGRect(x: 1 - crop.maxY, y: crop.minX, width: crop.height, height: crop.width)
    }

    mutating func rotateCounterclockwise() {
        for _ in 0..<3 { rotateClockwise() }
    }

    mutating func mirror() {
        mirrored.toggle()
        straighten = -straighten
        crop.origin.x = 1 - crop.maxX
    }

    static func turnedSize(_ size: CGSize, quarterTurns: Int) -> CGSize {
        quarterTurns % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
    }

    func pixelRect(in turned: CGSize) -> CGRect {
        let bounds = CGRect(origin: .zero, size: turned)
        let rect = cropRect(in: turned)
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

    // Maps a point of an upright image of `size` to the turned and mirrored image.
    func placement(of size: CGSize) -> CGAffineTransform {
        let turn = Self.turn(quarterTurns, size: size)
        guard mirrored else { return turn }
        return turn.concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: Self.turnedSize(size, quarterTurns: quarterTurns).width, ty: 0))
    }

    // Maps a point of the turned and mirrored image to the crop `rect` cuts from it, with the crop's origin at its top left.
    func cut(_ rect: CGRect) -> CGAffineTransform {
        guard straighten != 0 else { return CGAffineTransform(translationX: -rect.minX, y: -rect.minY) }
        return CGAffineTransform(translationX: -rect.midX, y: -rect.midY)
            .concatenating(CGAffineTransform(rotationAngle: straighten * .pi / 180))
            .concatenating(CGAffineTransform(translationX: rect.width / 2, y: rect.height / 2))
    }

    // Maps a point of the upright image of `size` into a canvas of `canvas` points that shows exactly the crop.
    func uprightToCrop(upright size: CGSize, canvas: CGSize) -> CGAffineTransform {
        let rect = cropRect(in: Self.turnedSize(size, quarterTurns: quarterTurns))
        return placement(of: size)
            .concatenating(cut(rect))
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

import CoreGraphics
import Foundation

enum CropHandle: CaseIterable, Hashable {
    case topLeading, top, topTrailing, trailing, bottomTrailing, bottom, bottomLeading, leading, body

    var movesLeft: Bool { [.topLeading, .leading, .bottomLeading].contains(self) }
    var movesRight: Bool { [.topTrailing, .trailing, .bottomTrailing].contains(self) }
    var movesTop: Bool { [.topLeading, .top, .topTrailing].contains(self) }
    var movesBottom: Bool { [.bottomLeading, .bottom, .bottomTrailing].contains(self) }

    // What a touch at `point` takes hold of. Handles reach further than they look, and further still outside the frame,
    // where there is nothing else to grab; a small frame keeps its middle for moving the picture.
    static func at(_ point: CGPoint, in frame: CGRect, reach: CGFloat) -> CropHandle {
        let x = min(reach, frame.width / 3), y = min(reach, frame.height / 3)
        let left = point.x < frame.minX + x, right = point.x > frame.maxX - x
        let top = point.y < frame.minY + y, bottom = point.y > frame.maxY - y
        switch (left, right, top, bottom) {
        case (true, _, true, _): return .topLeading
        case (true, _, _, true): return .bottomLeading
        case (_, true, true, _): return .topTrailing
        case (_, true, _, true): return .bottomTrailing
        case (true, _, _, _): return .leading
        case (_, true, _, _): return .trailing
        case (_, _, true, _): return .top
        case (_, _, _, true): return .bottom
        default: return .body
        }
    }
}

// A crop of a picture that may be turned behind it by any angle, in pixels of the turned and mirrored picture. The crop
// is upright on screen, so its own axes are turned against the picture's: `across` and `down` are its x and y there.
struct CropGeometry: Equatable {
    let picture: CGSize
    var centre: CGPoint
    var size: CGSize
    // In degrees, the picture clockwise behind the crop.
    var angle: Double

    init(_ edit: ImageEdit, upright: CGSize) {
        picture = ImageEdit.turnedSize(upright, quarterTurns: edit.quarterTurns)
        let rect = edit.cropRect(in: picture)
        centre = CGPoint(x: rect.midX, y: rect.midY)
        size = rect.size
        angle = edit.straighten
    }

    var normalized: CGRect {
        if angle == 0, abs(size.width - picture.width) < 0.01, abs(size.height - picture.height) < 0.01 { return ImageEdit.fullFrame }
        return CGRect(x: (centre.x - size.width / 2) / picture.width, y: (centre.y - size.height / 2) / picture.height,
                      width: size.width / picture.width, height: size.height / picture.height)
    }

    private var radians: Double { angle * .pi / 180 }
    private var across: CGVector { CGVector(dx: cos(radians), dy: -sin(radians)) }
    private var down: CGVector { CGVector(dx: sin(radians), dy: cos(radians)) }

    // A point given from the crop's centre along its own axes.
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: centre.x + x * across.dx + y * down.dx, y: centre.y + x * across.dy + y * down.dy)
    }

    // The turned crop's extent along the picture's axes.
    private var extent: CGSize {
        let c = abs(cos(radians)), s = abs(sin(radians))
        return CGSize(width: size.width * c + size.height * s, height: size.width * s + size.height * c)
    }

    // The nearest crop of the same shape that shows nothing outside the picture.
    func clamped() -> CropGeometry {
        var fitted = self
        let extent = extent
        let scale = min(1, picture.width / max(extent.width, 0.001), picture.height / max(extent.height, 0.001))
        fitted.size = CGSize(width: size.width * scale, height: size.height * scale)
        let half = CGSize(width: extent.width * scale / 2, height: extent.height * scale / 2)
        fitted.centre.x = min(max(half.width, centre.x), max(half.width, picture.width - half.width))
        fitted.centre.y = min(max(half.height, centre.y), max(half.height, picture.height - half.height))
        return fitted
    }

    // The picture follows fingers that went from `start` to `end`, both from the crop's centre in points, and spread by
    // `scale`. `pixels` is how many the crop has to a point before the move.
    func moved(from start: CGPoint, to end: CGPoint, scale: CGFloat, pixels: CGFloat, smallest: CGFloat) -> CropGeometry {
        let shortest = min(size.width, size.height)
        let factor = min(max(scale, 0.01), max(1, shortest / max(smallest, 0.001)))
        let held = point(start.x * pixels, start.y * pixels)
        var moved = self
        moved.size = CGSize(width: size.width / factor, height: size.height / factor)
        let shape = moved.clamped()
        // A crop that stopped growing at the picture's edges stops zooming there too.
        let reached = pixels * shape.size.width / max(size.width, 0.001)
        moved.size = shape.size
        moved.centre = CGPoint(x: held.x - end.x * reached * across.dx - end.y * reached * down.dx,
                               y: held.y - end.x * reached * across.dy - end.y * reached * down.dy)
        return moved.clamped()
    }

    // Moves the edges `handle` holds by `delta` pixels along the crop's axes, stopping at the picture and at `smallest`.
    func resized(_ handle: CropHandle, by delta: CGSize, smallest: CGFloat) -> CropGeometry {
        var left = -size.width / 2, right = size.width / 2, top = -size.height / 2, bottom = size.height / 2
        let narrowest = min(smallest, size.width), lowest = min(smallest, size.height)
        if handle.movesLeft || handle.movesRight {
            let reach = reach(along: across, from: [point(0, top), point(0, bottom)])
            if handle.movesLeft { left = min(max(left + delta.width, reach.lowerBound), right - narrowest) }
            if handle.movesRight { right = max(min(right + delta.width, reach.upperBound), left + narrowest) }
        }
        if handle.movesTop || handle.movesBottom {
            let reach = reach(along: down, from: [point(left, 0), point(right, 0)])
            if handle.movesTop { top = min(max(top + delta.height, reach.lowerBound), bottom - lowest) }
            if handle.movesBottom { bottom = max(min(bottom + delta.height, reach.upperBound), top + lowest) }
        }
        var resized = self
        resized.centre = point((left + right) / 2, (top + bottom) / 2)
        resized.size = CGSize(width: right - left, height: bottom - top)
        return resized
    }

    // How far every one of `points` can go each way along `axis` and stay in the picture.
    private func reach(along axis: CGVector, from points: [CGPoint]) -> ClosedRange<CGFloat> {
        var lower = -CGFloat.greatestFiniteMagnitude, upper = CGFloat.greatestFiniteMagnitude
        for point in points {
            for (start, step, length) in [(point.x, axis.dx, picture.width), (point.y, axis.dy, picture.height)] where abs(step) > 1e-9 {
                let ends = [-start / step, (length - start) / step].sorted()
                lower = max(lower, ends[0])
                upper = min(upper, ends[1])
            }
        }
        return min(lower, 0)...max(upper, 0)
    }

    func straightened(to degrees: Double) -> CropGeometry {
        var turned = self
        turned.angle = min(max(-ImageEdit.steepest, degrees), ImageEdit.steepest)
        return turned.clamped()
    }

    // The largest crop of width `ratio` times its height, as near to this one as the picture allows.
    func shaped(_ ratio: CGFloat) -> CropGeometry {
        var shaped = self
        let height = max(picture.width, picture.height)
        shaped.size = CGSize(width: height * ratio, height: height)
        return shaped.clamped()
    }

    func frame(in stage: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0 else { return CGRect(x: stage.midX, y: stage.midY, width: 0, height: 0) }
        let scale = min(stage.width / size.width, stage.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: stage.midX - fitted.width / 2, y: stage.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
    }
}

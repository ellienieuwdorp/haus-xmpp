import CoreGraphics
import QuartzCore

// Turns touches or mouse drags into a crop. Every position is in the stage's own fixed coordinates and every move is
// measured from where the drag began, so what the finger holds stays under it. The state learns the crop when the drag
// ends; the crop then grows to fill the stage.
@MainActor final class CropStage {
    let layer = CropStageLayer()
    let state: PhotoEditState
    var reducesMotion = false
    private var rest = CGRect.zero
    private var geometry: CropGeometry
    private var frame = CGRect.zero
    private var drag: Drag?

    private struct Drag {
        let handle: CropHandle
        let start: [CGPoint]
        let geometry: CropGeometry
        let frame: CGRect
        var pixels: CGFloat { geometry.size.width / max(frame.width, 0.001) }
    }

    // The frame gets no smaller than a finger can hold.
    private static let smallestFrame: CGFloat = 60
    private static let settling: CFTimeInterval = 0.25

    init(state: PhotoEditState) {
        self.state = state
        geometry = state.geometry
        layer.set(image: state.image, drawing: state.drawingPreview)
        state.stageChanged = { [weak self] animated in self?.stateChanged(animated: animated) }
    }

    // What a pointer at `point` would take hold of.
    func handle(at point: CGPoint, reach: CGFloat) -> CropHandle { CropHandle.at(point, in: frame, reach: reach) }

    // `rest` is where a crop comes to rest inside `bounds`.
    func layout(bounds: CGRect, rest: CGRect) {
        guard bounds != layer.bounds || rest != self.rest else { return }
        self.rest = rest
        without { layer.bounds = bounds; layer.position = CGPoint(x: bounds.midX, y: bounds.midY) }
        settle(animated: false)
    }

    // Also when a finger joins or leaves: the drag goes on from what is on screen.
    func begin(_ points: [CGPoint], reach: CGFloat) {
        guard let first = points.first else { return }
        // A touch during the settling takes hold of the frame where it is, not where it was going.
        if drag == nil, frame != layer.shownFrame, layer.shownFrame.width > 1 { frame = layer.shownFrame }
        layer.stopAnimations()
        let handle = points.count > 1 ? .body : drag.map(\.handle) ?? CropHandle.at(first, in: frame, reach: reach)
        drag = Drag(handle: handle, start: points, geometry: geometry, frame: frame)
        show(active: true)
    }

    // True when the crop could not follow all the way.
    @discardableResult func move(_ points: [CGPoint]) -> Bool {
        guard let drag, points.count == drag.start.count, let first = points.first, let start = drag.start.first else { return false }
        let limited: Bool
        if drag.handle == .body {
            let before = Self.spread(drag.start), now = Self.spread(points)
            let centre = CGPoint(x: drag.frame.midX, y: drag.frame.midY)
            let from = before.centre - centre, to = now.centre - centre
            let scale = before.distance > 1 ? now.distance / before.distance : 1
            geometry = drag.geometry.moved(from: from, to: to, scale: scale, pixels: drag.pixels, smallest: smallest(drag.geometry))
            let held = drag.geometry.point(from.x * drag.pixels, from.y * drag.pixels)
            let pixels = geometry.size.width / max(drag.frame.width, 0.001), under = geometry.point(to.x * pixels, to.y * pixels)
            limited = hypot(held.x - under.x, held.y - under.y) > 0.5 * drag.pixels
        } else {
            let delta = CGSize(width: (first.x - start.x) * drag.pixels, height: (first.y - start.y) * drag.pixels)
            geometry = drag.geometry.resized(drag.handle, by: delta, smallest: Self.smallestFrame * drag.pixels)
            frame = Self.frame(of: geometry, in: drag.geometry, at: drag.frame)
            let wanted = drag.handle.edges(of: drag.frame, movedBy: CGSize(width: first.x - start.x, height: first.y - start.y))
            limited = abs(wanted.width - frame.width) > 0.5 || abs(wanted.height - frame.height) > 0.5
        }
        show(active: true)
        return limited
    }

    func end() {
        guard drag != nil else { return }
        drag = nil
        if geometry == state.geometry { settle(animated: true) } else { state.crop(geometry) }
    }

    // A trackpad or a wheel: the picture moves and grows behind a frame that stays.
    func scroll(by delta: CGSize, zoom: CGFloat = 1, at point: CGPoint) {
        guard drag == nil else { return }
        let centre = CGPoint(x: frame.midX, y: frame.midY), from = point - centre
        geometry = geometry.moved(from: from, to: CGPoint(x: from.x + delta.width, y: from.y + delta.height), scale: zoom,
                                  pixels: geometry.size.width / max(frame.width, 0.001), smallest: smallest(geometry))
        show(active: true)
    }

    func endScroll() {
        guard drag == nil else { return }
        if geometry == state.geometry { settle(animated: true) } else { state.crop(geometry) }
    }

    private func smallest(_ geometry: CropGeometry) -> CGFloat {
        min(geometry.picture.width, geometry.picture.height) * ImageEdit.smallestCrop
    }

    private func stateChanged(animated: Bool) {
        layer.set(image: state.image, drawing: state.drawingPreview)
        guard drag == nil else { return }
        geometry = state.geometry
        settle(animated: animated)
    }

    private func settle(animated: Bool) {
        geometry = state.geometry
        frame = geometry.frame(in: rest)
        guard animated, !reducesMotion else { return show(active: false) }
        CATransaction.begin()
        CATransaction.setAnimationDuration(Self.settling)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        layer.show(geometry, edit: state.current, upright: state.size, frame: frame, active: false)
        CATransaction.commit()
    }

    private func show(active: Bool) {
        without { layer.show(geometry, edit: state.current, upright: state.size, frame: frame, active: active) }
    }

    private func without(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    // The picture stays still while an edge moves, so the frame follows from how the crop changed.
    private static func frame(of geometry: CropGeometry, in before: CropGeometry, at frame: CGRect) -> CGRect {
        let points = frame.width / max(before.size.width, 0.001), turn = before.angle * .pi / 180
        let moved = CGPoint(x: geometry.centre.x - before.centre.x, y: geometry.centre.y - before.centre.y)
            .applying(CGAffineTransform(rotationAngle: turn))
        let size = CGSize(width: geometry.size.width * points, height: geometry.size.height * points)
        return CGRect(x: frame.midX + moved.x * points - size.width / 2, y: frame.midY + moved.y * points - size.height / 2,
                      width: size.width, height: size.height)
    }

    private static func spread(_ points: [CGPoint]) -> (centre: CGPoint, distance: CGFloat) {
        guard points.count > 1 else { return (points.first ?? .zero, 0) }
        return (CGPoint(x: (points[0].x + points[1].x) / 2, y: (points[0].y + points[1].y) / 2),
                hypot(points[0].x - points[1].x, points[0].y - points[1].y))
    }
}

// What VoiceOver and the keyboard do without a drag.
extension CropStage {
    static let edges: [(handle: CropHandle, label: String)] = [
        (.top, "Top edge"), (.bottom, "Bottom edge"), (.leading, "Left edge"), (.trailing, "Right edge")
    ]

    // Where a pointer would take hold of it.
    func target(of handle: CropHandle) -> CGRect {
        let frame = state.geometry.frame(in: rest)
        guard handle != .body else { return frame }
        let centre = CGPoint(x: handle.movesLeft ? frame.minX : handle.movesRight ? frame.maxX : frame.midX,
                             y: handle.movesTop ? frame.minY : handle.movesBottom ? frame.maxY : frame.midY)
        return CGRect(x: centre.x - 22, y: centre.y - 22, width: 44, height: 44)
    }

    func value(of handle: CropHandle) -> String {
        let crop = state.current.crop
        let cut: CGFloat
        switch handle {
        case .top: cut = crop.minY
        case .bottom: cut = 1 - crop.maxY
        case .leading: cut = crop.minX
        case .trailing: cut = 1 - crop.maxX
        default: return "\(Self.percent(crop.width)) percent wide, \(Self.percent(crop.height)) percent high"
        }
        return "\(Self.percent(cut)) percent cut off"
    }

    // Five percent of the crop at a time, the whole crop from opposite corners; a positive step cuts less.
    func step(_ handle: CropHandle, by direction: CGFloat) {
        let before = state.geometry, smallest = smallest(before)
        let x = before.size.width * 0.05 * direction, y = before.size.height * 0.05 * direction
        state.crop((handle == .body ? [.topLeading, .bottomTrailing] : [handle]).reduce(before) { geometry, handle in
            geometry.resized(handle, by: CGSize(width: handle.movesLeft ? -x : x, height: handle.movesTop ? -y : y), smallest: smallest)
        })
    }

    // The crop moves over the picture by these parts of its own size.
    func nudge(_ x: CGFloat, _ y: CGFloat) {
        var moved = state.geometry
        moved.centre = moved.point(moved.size.width * x, moved.size.height * y)
        state.crop(moved.clamped())
    }

    private static func percent(_ part: CGFloat) -> Int { Int((max(0, part) * 100).rounded()) }
}

private extension CropHandle {
    // How large the frame would be if nothing stopped the drag.
    func edges(of frame: CGRect, movedBy delta: CGSize) -> CGSize {
        CGSize(width: frame.width + (movesRight ? delta.width : movesLeft ? -delta.width : 0),
               height: frame.height + (movesBottom ? delta.height : movesTop ? -delta.height : 0))
    }
}

private func - (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }

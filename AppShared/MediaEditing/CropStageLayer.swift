import QuartzCore

// The picture behind the crop, the shade around it and the frame with its handles. Every move sets layer frames and one
// transform, so nothing is drawn or decoded again during a drag.
final class CropStageLayer: CALayer {
    private let pivot = CALayer()
    private let picture = CALayer()
    private let drawing = CALayer()
    private let shades = (0..<4).map { _ in CALayer() }
    private let border = CALayer()
    private let grid = (0..<4).map { _ in CALayer() }
    private let marks = (0..<12).map { _ in CALayer() }

    override init() {
        super.init()
        let white = CGColor(gray: 1, alpha: 1)
        masksToBounds = true
        backgroundColor = CGColor(gray: 0, alpha: 1)
        for layer in [picture, drawing] {
            layer.anchorPoint = .zero
            // The bitmap is larger than the screen shows it.
            layer.minificationFilter = .trilinear
            pivot.addSublayer(layer)
        }
        border.borderColor = white
        border.borderWidth = 1
        shades.forEach { $0.backgroundColor = CGColor(gray: 0, alpha: 1) }
        grid.forEach { $0.backgroundColor = CGColor(gray: 1, alpha: 0.7) }
        marks.forEach { $0.backgroundColor = white }
        for layer in [pivot] + shades + grid + [border] + marks { addSublayer(layer) }
    }

    override init(layer: Any) { super.init(layer: layer) }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(image: CGImage, drawing overlay: CGImage?) {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        picture.bounds = bounds
        drawing.bounds = bounds
        picture.contents = image
        drawing.contents = overlay
    }

    // Where the frame is on screen, part-way through an animation.
    var shownFrame: CGRect { border.presentation()?.frame ?? border.frame }

    func stopAnimations() {
        for layer in [pivot, picture, drawing, border] + shades + grid + marks { layer.removeAllAnimations() }
    }

    func show(_ geometry: CropGeometry, edit: ImageEdit, upright: CGSize, frame: CGRect, active: Bool) {
        // The turned picture's transform without its offset: the pivot carries it, and turns about the crop's centre.
        let placement = edit.placement(of: upright)
        let scale = frame.width / max(geometry.size.width, 0.001)
        pivot.position = CGPoint(x: frame.midX, y: frame.midY)
        pivot.setAffineTransform(CGAffineTransform(a: placement.a, b: placement.b, c: placement.c, d: placement.d, tx: 0, ty: 0)
            .concatenating(CGAffineTransform(rotationAngle: geometry.angle * .pi / 180))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale)))
        let centre = geometry.centre.applying(placement.inverted())
        let origin = CGPoint(x: -centre.x, y: -centre.y)
        picture.position = origin
        drawing.position = origin
        border.frame = frame
        shade(around: frame, opacity: active ? 0.5 : 0.8)
        for (index, line) in grid.enumerated() {
            let third = CGFloat(index % 2 + 1) / 3
            line.frame = index < 2 ? CGRect(x: frame.minX + frame.width * third, y: frame.minY, width: 0.5, height: frame.height)
                : CGRect(x: frame.minX, y: frame.minY + frame.height * third, width: frame.width, height: 0.5)
            line.opacity = active ? 1 : 0
        }
        for (mark, rect) in zip(marks, Self.marks(around: frame)) { mark.frame = rect }
    }

    private func shade(around frame: CGRect, opacity: Float) {
        let sides = [CGRect(x: 0, y: 0, width: bounds.width, height: max(0, frame.minY)),
                     CGRect(x: 0, y: frame.maxY, width: bounds.width, height: max(0, bounds.height - frame.maxY)),
                     CGRect(x: 0, y: frame.minY, width: max(0, frame.minX), height: frame.height),
                     CGRect(x: frame.maxX, y: frame.minY, width: max(0, bounds.width - frame.maxX), height: frame.height)]
        for (shade, side) in zip(shades, sides) {
            shade.frame = side
            shade.opacity = opacity
        }
    }

    // A thick L outside each corner and a short bar outside the middle of each edge.
    private static func marks(around frame: CGRect) -> [CGRect] {
        let thick: CGFloat = 3, arm = min(20, frame.width / 4, frame.height / 4), outer = frame.insetBy(dx: -thick, dy: -thick)
        let corners = [outer.minX, outer.maxX - thick].flatMap { x in
            [outer.minY, outer.maxY - arm].map { CGRect(x: x, y: $0, width: thick, height: arm) }
        } + [outer.minY, outer.maxY - thick].flatMap { y in
            [outer.minX, outer.maxX - arm].map { CGRect(x: $0, y: y, width: arm, height: thick) }
        }
        return corners + [CGRect(x: frame.midX - arm / 2, y: outer.minY, width: arm, height: thick),
                          CGRect(x: frame.midX - arm / 2, y: frame.maxY, width: arm, height: thick),
                          CGRect(x: outer.minX, y: frame.midY - arm / 2, width: thick, height: arm),
                          CGRect(x: frame.maxX, y: frame.midY - arm / 2, width: thick, height: arm)]
    }
}

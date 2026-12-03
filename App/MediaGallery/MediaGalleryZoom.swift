import UIKit

@MainActor
protocol MediaGalleryZoomHost: UIViewController {
    // The current page's view, which the zoom moves and scales.
    var zoomedView: UIView? { get }
    // Where the current item is drawn, in the host view's coordinates, with no zoom transform applied.
    var zoomedMediaRect: CGRect? { get }
    // The view showing the current item outside the gallery, when one is on screen.
    var zoomSource: UIView? { get }
    // The untransformed view holding the pages, which the zoom clips to the source's shape while the item flies.
    var zoomedContainer: UIView? { get }
    func dragMayBegin(at point: CGPoint) -> Bool
    // 0 shows the gallery's background and controls, 1 hides them.
    func showClosingProgress(_ progress: CGFloat)
}

// Grows the item out of the view showing it and shrinks it back in, aspect-fill and cut to that view's visible, rounded
// shape, as the view draws it; fades without one or with Reduce Motion. `overFullScreen` keeps the chat underneath,
// so SwiftUI never sees it leave.
@MainActor
final class MediaGalleryZoom: NSObject, UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning, UIGestureRecognizerDelegate {
    static let closingDistance: CGFloat = 110
    static let closingSpeed: CGFloat = 700
    static let smallestScale: CGFloat = 0.55

    weak var host: (any MediaGalleryZoomHost)?
    // Begins downward on the item, then follows the finger 1:1 in any direction.
    let pan = UIPanGestureRecognizer()
    private var presenting = true
    private var anchor = CGPoint.zero
    private var releaseVelocity = CGPoint.zero

    override init() {
        super.init()
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        pan.addTarget(self, action: #selector(panned))
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        self.presenting = true
        return self
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        presenting = false
        return self
    }

    func transitionDuration(using context: (any UIViewControllerContextTransitioning)?) -> TimeInterval { 0.42 }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        guard let host, let view = host.view else { return context.completeTransition(!context.transitionWasCancelled) }
        if presenting {
            context.containerView.addSubview(view)
            view.frame = context.finalFrame(for: host)
            view.layoutIfNeeded()
        }
        let opening = presenting
        let source = host.zoomSource
        let landing = source.flatMap { Self.landing(of: $0, in: view) }
        let finish = { (_: UIViewAnimatingPosition) in
            source?.alpha = 1
            host.zoomedContainer?.mask = nil
            context.completeTransition(!context.transitionWasCancelled)
        }
        guard !UIAccessibility.isReduceMotionEnabled, let landing, let container = host.zoomedContainer, let content = host.zoomedView,
              let media = host.zoomedMediaRect, let shrunk = Self.transform(from: media, to: landing.frame, in: view) else {
            view.alpha = opening ? 0 : 1
            let fade = UIViewPropertyAnimator(duration: 0.25, curve: .easeInOut) { view.alpha = opening ? 1 : 0 }
            fade.addCompletion(finish)
            return fade.startAnimation()
        }
        let centre = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        let whole = view.convert(opening ? media : Self.apply(content.transform, to: media, about: centre), to: container)
        let landed = view.convert(landing.visible, to: container)
        let clip = MediaGalleryZoomClip()
        clip.shape(opening ? landed : whole, corners: opening ? landing.corners : .square, curve: landing.curve)
        container.mask = clip
        source?.alpha = 0
        if opening {
            content.transform = shrunk
            host.showClosingProgress(1)
        }
        let velocity = opening ? 0 : Self.relativeVelocity(releaseVelocity, from: content.transform, to: shrunk, in: view)
        let spring = UIViewPropertyAnimator(duration: transitionDuration(using: context),
                                            timingParameters: UISpringTimingParameters(dampingRatio: opening ? 0.86 : 0.92,
                                                                                       initialVelocity: CGVector(dx: velocity, dy: velocity)))
        spring.addAnimations {
            content.transform = opening ? .identity : shrunk
            clip.shape(opening ? whole : landed, corners: opening ? .square : landing.corners, curve: landing.curve)
            host.showClosingProgress(opening ? 0 : 1)
        }
        spring.addCompletion(finish)
        spring.startAnimation()
    }

    func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === pan, let host, let view = host.view else { return true }
        let velocity = pan.velocity(in: view)
        return velocity.y > abs(velocity.x) && host.dragMayBegin(at: pan.location(in: view))
    }

    @objc private func panned() {
        guard let host, let view = host.view, let content = host.zoomedView else { return }
        let translation = pan.translation(in: view)
        switch pan.state {
        case .began:
            anchor = CGPoint(x: pan.location(in: view).x - translation.x, y: pan.location(in: view).y - translation.y)
            follow(translation, content: content, in: view)
        case .changed:
            follow(translation, content: content, in: view)
        case .ended, .cancelled, .failed:
            let velocity = pan.velocity(in: view)
            if pan.state == .ended, Self.closes(translation: translation, velocity: velocity) {
                releaseVelocity = velocity
                host.dismiss(animated: true)
            } else {
                springBack(content, velocity: velocity, in: view)
            }
        default:
            break
        }
    }

    private func follow(_ translation: CGPoint, content: UIView, in view: UIView) {
        let progress = Self.progress(translation, in: view.bounds)
        let scale = 1 - (1 - Self.smallestScale) * progress
        content.transform = Self.transform(translation: translation, scale: scale, anchor: anchor,
                                           centre: CGPoint(x: view.bounds.midX, y: view.bounds.midY))
        host?.showClosingProgress(progress)
    }

    private func springBack(_ content: UIView, velocity: CGPoint, in view: UIView) {
        let speed = Self.relativeVelocity(velocity, from: content.transform, to: .identity, in: view)
        let spring = UIViewPropertyAnimator(duration: 0.4, timingParameters: UISpringTimingParameters(dampingRatio: 0.85,
                                                                                                    initialVelocity: CGVector(dx: speed, dy: speed)))
        spring.addAnimations { [weak self] in
            content.transform = .identity
            self?.host?.showClosingProgress(0)
        }
        spring.startAnimation()
    }

    // How far a drag has gone toward closing: half the screen's height in any direction is all the way.
    static func progress(_ translation: CGPoint, in bounds: CGRect) -> CGFloat {
        guard bounds.height > 0 else { return 0 }
        return min(1, hypot(translation.x, translation.y) / (bounds.height / 2))
    }

    // Down past the distance unless flicked back up, or down faster than the speed.
    static func closes(translation: CGPoint, velocity: CGPoint) -> Bool {
        (translation.y > closingDistance && velocity.y > -closingSpeed / 2) || velocity.y > closingSpeed
    }

    // A transform about `centre` that scales by `scale` and keeps the point under the finger under it: `anchor`, where
    // the drag began, lands at `anchor + translation`.
    static func transform(translation: CGPoint, scale: CGFloat, anchor: CGPoint, centre: CGPoint) -> CGAffineTransform {
        let x = translation.x + (1 - scale) * (anchor.x - centre.x)
        let y = translation.y + (1 - scale) * (anchor.y - centre.y)
        return CGAffineTransform(translationX: x, y: y).scaledBy(x: scale, y: scale)
    }

    // The transform about the view's centre that puts `rect` over `target` as aspect-fill draws it there: centre on
    // centre, scaled to cover it; nil without both.
    static func transform(from rect: CGRect?, to target: CGRect?, in view: UIView) -> CGAffineTransform? {
        guard let rect, let target, rect.width > 0, rect.height > 0, target.width > 0, target.height > 0 else { return nil }
        let scale = max(target.width / rect.width, target.height / rect.height)
        let centre = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        return CGAffineTransform(translationX: target.midX - centre.x - scale * (rect.midX - centre.x),
                                 y: target.midY - centre.y - scale * (rect.midY - centre.y)).scaledBy(x: scale, y: scale)
    }

    // A spring's initial velocity is in units of the whole distance per second: the release speed along the way still
    // to go, over that distance.
    static func relativeVelocity(_ velocity: CGPoint, from start: CGAffineTransform, to end: CGAffineTransform, in view: UIView) -> CGFloat {
        let way = CGPoint(x: end.tx - start.tx, y: end.ty - start.ty)
        let distance = hypot(way.x, way.y)
        guard distance > 1 else { return 0 }
        return max(0, (velocity.x * way.x + velocity.y * way.y) / distance) / distance
    }

    // Where `rect` lands under `transform` about `centre`, as UIKit applies a view's transform.
    static func apply(_ transform: CGAffineTransform, to rect: CGRect, about centre: CGPoint) -> CGRect {
        rect.offsetBy(dx: -centre.x, dy: -centre.y).applying(transform).offsetBy(dx: centre.x, dy: centre.y)
    }

    struct Corners: Equatable {
        var topLeft: CGFloat = 0
        var topRight: CGFloat = 0
        var bottomLeft: CGFloat = 0
        var bottomRight: CGFloat = 0
        static let square = Corners()
    }

    // A view that clips what it holds: its frame in the gallery's coordinates and its corners.
    struct Clip {
        var frame: CGRect
        var corners = Corners.square
        var curve = CALayerCornerCurve.continuous
    }

    // How the source shows its item: drawn into `frame`, seen through `visible` with rounded `corners`.
    struct Landing: Equatable {
        var frame: CGRect
        var visible: CGRect
        var corners: Corners
        var curve: CALayerCornerCurve
    }

    // The source's rect cut by every clip around it. A clip's rounded corner shapes the visible rect's corner where the
    // two meet; nil when nothing of the source shows.
    static func landing(frame: CGRect, clips: [Clip]) -> Landing? {
        let visible = clips.reduce(frame) { $0.intersection($1.frame) }
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return nil }
        let limit = min(visible.width, visible.height) / 2
        var corners = Corners.square
        var curve = CALayerCornerCurve.continuous
        var largest: CGFloat = 0
        let meets = { (a: CGPoint, b: CGPoint) in abs(a.x - b.x) < 0.5 && abs(a.y - b.y) < 0.5 }
        let points: [(WritableKeyPath<Corners, CGFloat>, (CGRect) -> CGPoint)] = [
            (\.topLeft, { CGPoint(x: $0.minX, y: $0.minY) }), (\.topRight, { CGPoint(x: $0.maxX, y: $0.minY) }),
            (\.bottomLeft, { CGPoint(x: $0.minX, y: $0.maxY) }), (\.bottomRight, { CGPoint(x: $0.maxX, y: $0.maxY) }),
        ]
        for clip in clips {
            for (corner, point) in points where clip.corners[keyPath: corner] > corners[keyPath: corner] && meets(point(clip.frame), point(visible)) {
                corners[keyPath: corner] = min(limit, clip.corners[keyPath: corner])
                if clip.corners[keyPath: corner] > largest {
                    largest = clip.corners[keyPath: corner]
                    curve = clip.curve
                }
            }
        }
        return Landing(frame: frame, visible: visible, corners: corners, curve: curve)
    }

    // The source and each view around it that clips, up to its window.
    static func landing(of source: UIView, in view: UIView) -> Landing? {
        var clips: [Clip] = []
        var next: UIView? = source
        while let clip = next, !(clip is UIWindow) {
            if clip.clipsToBounds {
                clips.append(Clip(frame: clip.convert(clip.bounds, to: view), corners: corners(of: clip), curve: clip.layer.cornerCurve))
            }
            next = clip.superview
        }
        return landing(frame: source.convert(source.bounds, to: view), clips: clips)
    }

    // A corner configuration's radii, or the layer's radius on its masked corners.
    private static func corners(of view: UIView) -> Corners {
        let layer = view.layer
        let radius = { (corner: UIRectCorner, mask: CACornerMask) in
            max(view.effectiveRadius(corner: corner), layer.maskedCorners.contains(mask) ? layer.cornerRadius : 0)
        }
        return Corners(topLeft: radius(.topLeft, .layerMinXMinYCorner), topRight: radius(.topRight, .layerMaxXMinYCorner),
                       bottomLeft: radius(.bottomLeft, .layerMinXMaxYCorner), bottomRight: radius(.bottomRight, .layerMaxXMaxYCorner))
    }
}

// A mask with its own radius at each corner: four overlapping opaque quarters, each rounded at its outer corner. Its
// frame and radii animate in a view animation.
@MainActor
final class MediaGalleryZoomClip: UIView {
    private let quarters: [(view: UIView, corner: WritableKeyPath<MediaGalleryZoom.Corners, CGFloat>)]

    override init(frame: CGRect) {
        let masks: [(CACornerMask, WritableKeyPath<MediaGalleryZoom.Corners, CGFloat>)] = [
            (.layerMinXMinYCorner, \.topLeft), (.layerMaxXMinYCorner, \.topRight),
            (.layerMinXMaxYCorner, \.bottomLeft), (.layerMaxXMaxYCorner, \.bottomRight),
        ]
        quarters = masks.map { mask, corner in
            let quarter = UIView()
            quarter.backgroundColor = .black
            quarter.layer.maskedCorners = mask
            return (quarter, corner)
        }
        super.init(frame: frame)
        for quarter in quarters { addSubview(quarter.view) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func shape(_ rect: CGRect, corners: MediaGalleryZoom.Corners, curve: CALayerCornerCurve) {
        frame = rect
        // A point past the middle each way, so the quarters overlap and no seam shows between them.
        let width = min(rect.width, (rect.width / 2).rounded(.up) + 1), height = min(rect.height, (rect.height / 2).rounded(.up) + 1)
        let limit = min(width, height)
        for (index, quarter) in quarters.enumerated() {
            let x = index % 2 == 0 ? 0 : rect.width - width, y = index < 2 ? 0 : rect.height - height
            quarter.view.frame = CGRect(x: x, y: y, width: width, height: height)
            quarter.view.layer.cornerRadius = max(0, min(limit, corners[keyPath: quarter.corner]))
            quarter.view.layer.cornerCurve = curve
        }
    }
}

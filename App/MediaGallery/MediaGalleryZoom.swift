import UIKit

@MainActor
protocol MediaGalleryZoomHost: UIViewController {
    // The current page's view, which the zoom moves and scales.
    var zoomedView: UIView? { get }
    // Where the current item is drawn, in the host view's coordinates, with no zoom transform applied.
    var zoomedMediaRect: CGRect? { get }
    // The view showing the current item outside the gallery, when one is on screen.
    var zoomSource: UIView? { get }
    func dragMayBegin(at point: CGPoint) -> Bool
    // 0 shows the gallery's background and controls, 1 hides them.
    func showClosingProgress(_ progress: CGFloat)
}

// Grows the item out of its source view and shrinks it back into the view showing the current item; fades without one
// or with Reduce Motion. `overFullScreen` keeps the chat underneath, so SwiftUI never sees it leave.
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
        let flight = host.zoomedView.flatMap { content in
            Self.transform(from: host.zoomedMediaRect, to: source.map { $0.convert($0.bounds, to: view) }, in: view).map { (content, $0) }
        }
        let finish = { (_: UIViewAnimatingPosition) in
            source?.alpha = 1
            context.completeTransition(!context.transitionWasCancelled)
        }
        guard !UIAccessibility.isReduceMotionEnabled, let (content, shrunk) = flight else {
            view.alpha = opening ? 0 : 1
            let fade = UIViewPropertyAnimator(duration: 0.25, curve: .easeInOut) { view.alpha = opening ? 1 : 0 }
            fade.addCompletion(finish)
            return fade.startAnimation()
        }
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

    // The transform about the view's centre that puts `rect` on `target`, matching widths; nil without both.
    static func transform(from rect: CGRect?, to target: CGRect?, in view: UIView) -> CGAffineTransform? {
        guard let rect, let target, rect.width > 0, target.width > 0 else { return nil }
        let scale = target.width / rect.width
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
}

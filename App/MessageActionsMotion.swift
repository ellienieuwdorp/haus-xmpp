import UIKit

// Every animation of the press, the menu and its dismissal goes through here. UIView animations run in the render
// server at a rate Core Animation picks, which on ProMotion can stay below 120 Hz; a display link asking for 120 Hz
// holds the display there until the longest animation's deadline, and its callback only ends the hold.
@MainActor
enum MenuMotion {
    private static var link: CADisplayLink?
    private static var deadline: CFTimeInterval = 0

    // A spring settles in about twice its perceptual duration.
    static func spring(_ duration: TimeInterval, bounce: CGFloat = 0, velocity: CGFloat = 0, _ changes: @escaping () -> Void,
                       completion: ((Bool) -> Void)? = nil) {
        hold(2 * duration)
        UIView.animate(springDuration: duration, bounce: bounce, initialSpringVelocity: velocity, options: [.beginFromCurrentState, .allowUserInteraction],
                       animations: changes, completion: completion)
    }

    static func curve(_ duration: TimeInterval, delay: TimeInterval = 0, _ options: UIView.AnimationOptions, _ changes: @escaping () -> Void,
                      completion: ((Bool) -> Void)? = nil) {
        hold(delay + duration)
        UIView.animate(withDuration: duration, delay: delay, options: options.union([.beginFromCurrentState, .allowUserInteraction]),
                       animations: changes, completion: completion)
    }

    static func hold(_ duration: TimeInterval) {
        deadline = max(deadline, CACurrentMediaTime() + duration)
        guard link == nil else { return }
        let link = CADisplayLink(target: MenuMotionTick.shared, selector: #selector(MenuMotionTick.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    fileprivate static func tick(_ link: CADisplayLink) {
        guard link.timestamp >= deadline else { return }
        link.invalidate()
        self.link = nil
    }
}

@MainActor
private final class MenuMotionTick: NSObject {
    static let shared = MenuMotionTick()
    @objc func tick(_ link: CADisplayLink) { MenuMotion.tick(link) }
}

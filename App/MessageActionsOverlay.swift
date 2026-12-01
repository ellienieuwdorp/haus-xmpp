import OSLog
import UIKit
import XMPPProtocol

// Frames are window coordinates and ignore the press squeeze.
struct MessageActionsContext {
    let message: TimelineMessage
    let bubble: UIView
    let bubbleFrame: CGRect
    // A fixed shadow path avoids an offscreen pass.
    let bubbleShape: CGPath
    var sourceScale: CGFloat
    let reactions: UIView?
    let reactionsFrame: CGRect
    let actions: [MessageAction]
    let react: (String) -> Void
    let setSourceHidden: (Bool) -> Void
    // The keyboard may have moved it; nil once its cell shows another message.
    let currentBubbleFrame: () -> CGRect?
}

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

// Replaces UIContextMenuInteraction, which cannot host a tappable accessory above its preview. Attached to the window,
// not presented: a presentation resigns the composer at once, snapping the keyboard away without animation, and defers
// the first render by a runloop turn.
@MainActor
enum MessageActionsOverlay {
    static let signposter = OSSignposter(subsystem: "haus.xmpp.ios", category: "MessageMenu")
    private static var current: MessageActionsView?
    // Built off the window while the press squeeze runs: none of it reaches the render server until the squeeze's end
    // shows it.
    private static var prepared: (messageID: String, window: ObjectIdentifier, view: MessageActionsView)?

    static func prepare(in window: UIWindow, context: MessageActionsContext) {
        guard current == nil else { return }
        let preparing = signposter.beginInterval("prepare")
        defer { signposter.endInterval("prepare", preparing) }
        let view = MessageActionsView(context: context, frame: window.bounds, safeArea: window.safeAreaInsets)
        prepared = (context.message.id, ObjectIdentifier(window), view)
    }

    static func discardPrepared() {
        prepared = nil
    }

    // `willDismiss` returns true when the returning keyboard is about to put the live bubble back at its press frame;
    // the snapshot then springs there. `onDismiss` runs once the overlay is gone, before the chosen action.
    @discardableResult
    static func present(from presenter: UIViewController, context: MessageActionsContext,
                        willDismiss: @escaping (MessageAction.Kind?) -> Bool = { _ in false },
                        onDismiss: @escaping (MessageAction.Kind?) -> Void = { _ in }) -> Bool {
        guard current == nil, let window = presenter.view.window else { discardPrepared(); return false }
        let presenting = signposter.beginInterval("present")
        defer { signposter.endInterval("present", presenting) }
        if prepared?.messageID != context.message.id || prepared?.window != ObjectIdentifier(window) {
            prepare(in: window, context: context)
        }
        guard let overlay = prepared?.view else { return false }
        prepared = nil
        // The snapshot takes the live bubble's place in the same frame, so the blur never holds a twin of it.
        context.setSourceHidden(true)
        overlay.willDismiss = willDismiss
        overlay.finish = { [weak overlay] action in
            overlay?.removeFromSuperview()
            current = nil
            UIAccessibility.post(notification: .screenChanged, argument: nil)
            onDismiss(action?.kind)
            action?.perform()
        }
        window.addSubview(overlay)
        current = overlay
        // Started in this pass, before the timeline puts the keyboard away: in the next pass every move would join the
        // keyboard's animation block.
        overlay.enter(sourceScale: context.sourceScale)
        UIAccessibility.post(notification: .screenChanged, argument: overlay)
        return true
    }
}

private final class MessageActionsView: UIView {
    private enum Stage: Equatable {
        case source
        case open
        case closing(CGSize?)
    }

    private struct Layout {
        let block: CGRect
        let fitScale: CGFloat
        let groupTop: CGFloat
        let bubbleTop: CGFloat
        let menuTop: CGFloat
        var shifts: Bool { abs(bubbleTop - block.minY) > 1 || fitScale < 1 }
    }

    // The mover takes the stage's move and fit, the lift view the pop on top of it: neither retargets the other.
    @MainActor private struct Snapshot {
        let mover = UIView()
        let lift = UIView()
        let frame: CGRect
        // The bubble's centre, from the snapshot's own centre: the squeeze and the pop scale both pictures around it.
        let pivot: CGPoint
    }

    private static let gap: CGFloat = 14
    private static let pillHeight: CGFloat = 52
    private static let liftScale: CGFloat = 1.03
    private static let menuStartScale: CGFloat = 0.2
    private static let menuStartOpacity: CGFloat = 0.3
    private static let recentsKey = "recentReactions"
    private static var rowHeight: CGFloat { max(44, ceil(UIFont.preferredFont(forTextStyle: .body).lineHeight) + 22) }

    var willDismiss: (MessageAction.Kind?) -> Bool = { _ in false }
    var finish: (MessageAction?) -> Void = { _ in }
    private var context: MessageActionsContext
    private let safeArea: UIEdgeInsets
    private let blur = BlurScrimView()
    private let dismissTarget = UIView()
    private let group = PassThroughView()
    private var pill: ReactionStrip?
    private let reason = UILabel()
    private var recentsRow: ReactionStrip?
    private var emojiField: EmojiTextField?
    private var menu: MessageActionMenuView?
    private var snapshots: [Snapshot] = []
    private var stage = Stage.source
    private var entered = false
    // Set before the keyboard can come back, so the layout stops following it.
    private var dismissing = false
    private var choosingEmoji = false
    private var keyboardHeight: CGFloat = 0
    private var style = UIUserInterfaceStyle.unspecified
    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }
    private var message: TimelineMessage { context.message }
    private var selected: Set<String> { Set(message.reactions.filter(\.isSelected).map(\.emoji)) }
    private var recents: [String] {
        (UserDefaults.standard.string(forKey: Self.recentsKey) ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    init(context: MessageActionsContext, frame: CGRect, safeArea: UIEdgeInsets) {
        self.context = context
        self.safeArea = safeArea
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        accessibilityViewIsModal = true
        for view in [blur, dismissTarget] {
            view.frame = bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(view)
        }
        dismissTarget.isAccessibilityElement = true
        dismissTarget.accessibilityLabel = "Dismiss"
        dismissTarget.accessibilityTraits = .button
        dismissTarget.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tappedOutside)))
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragged(_:))))
        buildGroup()
        snapshots.append(makeSnapshot(context.bubble, frame: context.bubbleFrame, shadow: context.bubbleShape))
        if let reactions = context.reactions { snapshots.append(makeSnapshot(reactions, frame: context.reactionsFrame, shadow: nil)) }
        let menu = MessageActionMenuView(context.actions, rowHeight: Self.rowHeight, width: 250) { [weak self] in self?.dismiss($0) }
        menu.alpha = Self.menuStartOpacity
        addSubview(menu)
        self.menu = menu
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChange(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: MessageActionsView, _: UITraitCollection) in view.styleChanged() }
        place()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func buildGroup() {
        let pill = ReactionStrip(TimelineReaction.choices, selected: selected, enabled: message.canReact, height: Self.pillHeight,
                                 react: { [weak self] in self?.react($0) }, more: { [weak self] in self?.toggleEmoji() })
        for button in pill.buttons {
            button.transform = CGAffineTransform(translationX: 0, y: 24)
            button.alpha = 0
        }
        pill.alpha = message.canReact ? 1 : 0.45
        group.alpha = 0
        group.addSubview(pill)
        self.pill = pill
        addSubview(group)
        guard let text = message.reactionUnavailableReason else { return }
        reason.text = text
        reason.font = .preferredFont(forTextStyle: .caption1)
        reason.textColor = .secondaryLabel
        reason.textAlignment = .center
        reason.accessibilityIdentifier = "reactionUnavailableReason"
        group.addSubview(reason)
    }

    private func makeSnapshot(_ view: UIView, frame: CGRect, shadow: CGPath?) -> Snapshot {
        let snapshot = Snapshot(frame: frame, pivot: CGPoint(x: context.bubbleFrame.midX - frame.midX, y: context.bubbleFrame.midY - frame.midY))
        snapshot.mover.bounds = CGRect(origin: .zero, size: frame.size)
        snapshot.mover.center = CGPoint(x: frame.midX, y: frame.midY)
        snapshot.mover.isUserInteractionEnabled = false
        snapshot.lift.frame = snapshot.mover.bounds
        view.frame = snapshot.lift.bounds
        snapshot.lift.addSubview(view)
        snapshot.mover.addSubview(snapshot.lift)
        if let shadow {
            snapshot.lift.layer.shadowPath = shadow
            snapshot.lift.layer.shadowColor = UIColor.black.cgColor
            snapshot.lift.layer.shadowRadius = 14
            snapshot.lift.layer.shadowOffset = CGSize(width: 0, height: 12)
            snapshot.lift.layer.shadowOpacity = 0
        }
        addSubview(snapshot.mover)
        return snapshot
    }

    private func layout() -> Layout {
        // While More is on, the menu is gone and the emoji keyboard takes its room.
        let menuHeight = choosingEmoji ? 0 : CGFloat(context.actions.count) * Self.rowHeight
        let reasonHeight: CGFloat = message.reactionUnavailableReason == nil ? 0 : 22
        let header = Self.pillHeight + reasonHeight + (recentsRow == nil ? 0 : 44)
        let block = context.reactions == nil ? context.bubbleFrame : context.bubbleFrame.union(context.reactionsFrame)
        let top = safeArea.top + 8
        let bottom = bounds.height - max(safeArea.bottom, keyboardHeight) - 8
        let fitScale = min(1, max(0.3, (bottom - top - header - menuHeight - 2 * Self.gap) / block.height))
        let groupHeight = header + Self.gap + block.height * fitScale + Self.gap + menuHeight
        let groupTop = min(max(top, block.minY - Self.pillHeight - reasonHeight - Self.gap), max(top, bottom - groupHeight))
        let bubbleTop = groupTop + header + Self.gap
        return Layout(block: block, fitScale: fitScale, groupTop: groupTop, bubbleTop: bubbleTop, menuTop: bubbleTop + block.height * fitScale + Self.gap)
    }

    // Puts every moving part where the stage and the layout want it; inside an animation block, that moves them.
    private func place() {
        let layout = layout()
        let width = bounds.width - 32
        var groupHeight: CGFloat = 0
        UIView.performWithoutAnimation { groupHeight = arrangeGroup(width: width) }
        let ride: CGFloat = switch stage {
        case .source: layout.block.minY - layout.bubbleTop
        case .open, .closing(.none): 0
        case .closing(.some(let moved)): layout.block.minY + moved.height - layout.bubbleTop
        }
        group.bounds = CGRect(x: 0, y: 0, width: width, height: groupHeight)
        group.center = CGPoint(x: 16 + width / 2, y: layout.groupTop + groupHeight / 2)
        group.transform = CGAffineTransform(translationX: 0, y: ride)
        for snapshot in snapshots {
            snapshot.mover.transform = transform(of: snapshot, layout: layout)
            snapshot.mover.alpha = stage == .closing(nil) ? 0 : 1
        }
        guard let menu else { return }
        let outgoing = message.isOutgoing
        let size = menu.bounds.size
        menu.center = CGPoint(x: outgoing ? bounds.width - 16 - size.width / 2 : 16 + size.width / 2, y: layout.menuTop + size.height / 2)
        let corner = CGPoint(x: (outgoing ? 1 : -1) * size.width / 2, y: -size.height / 2)
        let menuTop: CGFloat = switch stage {
        case .source: layout.block.maxY + Self.gap
        case .open, .closing(.none): layout.menuTop
        case .closing(.some(let moved)): layout.block.maxY + moved.height + Self.gap
        }
        let scale = stage != .open ? Self.menuStartScale : choosingEmoji ? 0.9 : 1
        menu.transform = .scale(scale, about: corner).concatenating(CGAffineTransform(translationX: 0, y: menuTop - layout.menuTop))
    }

    // A fit scale (bubble taller than the screen) keeps the outer top corner fixed so the group stays against its side.
    private func transform(of snapshot: Snapshot, layout: Layout) -> CGAffineTransform {
        let frame = snapshot.frame
        switch stage {
        case .source:
            return .scale(context.sourceScale, about: snapshot.pivot)
        case .open, .closing(.none):
            let corner = CGPoint(x: (message.isOutgoing ? 1 : -1) * frame.width / 2, y: -frame.height / 2)
            let top = layout.bubbleTop + (frame.minY - layout.block.minY) * layout.fitScale
            return .scale(layout.fitScale, about: corner).concatenating(CGAffineTransform(translationX: 0, y: top - frame.minY))
        case .closing(.some(let moved)):
            return CGAffineTransform(translationX: moved.width, y: moved.height)
        }
    }

    // Stacks the pill, the reason and the recents 6 points apart against the bubble's side; returns the height.
    private func arrangeGroup(width: CGFloat) -> CGFloat {
        let views: [UIView?] = [pill, message.reactionUnavailableReason == nil ? nil : reason, recentsRow]
        var y: CGFloat = 0
        for view in views.compactMap({ $0 }) {
            let fitted = CGSize(width: min(width, reason.intrinsicContentSize.width + 24), height: reason.intrinsicContentSize.height)
            let size = view === reason ? fitted : view.bounds.size
            view.frame = CGRect(x: message.isOutgoing ? width - size.width : 0, y: y, width: size.width, height: size.height)
            y += size.height + 6
        }
        return y - 6
    }

    func enter(sourceScale: CGFloat) {
        guard !entered else { return }
        entered = true
        style = window?.traitCollection.userInterfaceStyle ?? .unspecified
        context.sourceScale = sourceScale
        place()
        stage = .open
        let pillDelay = reduceMotion ? 0 : layout().shifts ? 0.1 : 0
        blur.setActive(true)
        MenuMotion.curve(0.15, delay: pillDelay, .curveEaseOut) { [self] in group.alpha = 1 }
        MenuMotion.curve(0.25, .curveEaseOut) { [self] in menu?.alpha = 1 }
        fadeShadow(to: 0.18)
        let buttons = pill?.buttons ?? []
        if reduceMotion {
            place()
            buttons.forEach { $0.transform = .identity; $0.alpha = 1 }
            return
        }
        // Initial velocity 1, so the first frame after the squeeze already moves instead of easing out of rest.
        MenuMotion.spring(0.4, bounce: 0.25, velocity: 1) { [self] in place() }
        for (index, button) in buttons.enumerated() {
            MenuMotion.curve(0.2, delay: pillDelay + Double(index) * 0.01, .curveEaseIn) { button.transform = .identity; button.alpha = 1 }
        }
        MenuMotion.spring(0.18, bounce: 0.35) { [self] in setLifted(true) }
        // The pop turns back once its spring reaches the top, as a second spring from wherever the first one is.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self, !dismissing else { return }
            MenuMotion.spring(0.32, bounce: 0.3) { self.setLifted(false) }
        }
    }

    private func setLifted(_ lifted: Bool) {
        for snapshot in snapshots { snapshot.lift.transform = lifted ? .scale(Self.liftScale, about: snapshot.pivot) : .identity }
    }

    private func dismiss(_ action: MessageAction?) {
        // A prepared overlay that never entered is not on screen: nothing to close.
        guard entered, !dismissing else { return }
        dismissing = true
        isUserInteractionEnabled = false
        let returnsToPress = willDismiss(action?.kind)
        let moved = returnsToPress ? CGSize.zero : context.currentBubbleFrame().flatMap { live -> CGSize? in
            guard live.intersects(bounds) else { return nil }
            return CGSize(width: live.minX - context.bubbleFrame.minX, height: live.minY - context.bubbleFrame.minY)
        }
        stage = .closing(moved)
        let done = { [self] in
            context.setSourceHidden(false)
            finish(action)
        }
        if reduceMotion {
            done()
            return
        }
        blur.setActive(false)
        MenuMotion.curve(0.25, .curveEaseOut) { [self] in group.alpha = 0; menu?.alpha = 0 }
        fadeShadow(to: 0)
        // No overshoot: the snapshot must land exactly on the live bubble before it reappears.
        MenuMotion.spring(0.3, velocity: 1) { [self] in place(); setLifted(false) } completion: { _ in done() }
    }

    // A layer shadow on a fixed path, faded with Core Animation, so the spring moves a cached layer.
    private func fadeShadow(to target: Float) {
        guard let layer = snapshots.first?.lift.layer, layer.shadowPath != nil, layer.shadowOpacity != target else { return }
        MenuMotion.hold(0.4)
        let fade = CABasicAnimation(keyPath: "shadowOpacity")
        fade.fromValue = layer.presentation()?.shadowOpacity ?? layer.shadowOpacity
        fade.toValue = target
        fade.duration = 0.4
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.shadowOpacity = target
        layer.add(fade, forKey: "shadowOpacity")
    }

    // The emoji field is there whenever More is on, so the emoji keyboard opens with or without recent reactions.
    private func toggleEmoji() {
        choosingEmoji.toggle()
        let leaving = recentsRow
        emojiField?.removeFromSuperview()
        emojiField = nil
        recentsRow = nil
        if choosingEmoji {
            let field = EmojiTextField(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            field.alpha = 0.02
            field.autocorrectionType = .no
            field.accessibilityLabel = "Emoji"
            field.addTarget(self, action: #selector(emojiTyped(_:)), for: .editingChanged)
            group.addSubview(field)
            emojiField = field
            if !recents.isEmpty {
                let row = ReactionStrip(recents, selected: selected, enabled: message.canReact, height: 44, react: { [weak self] in self?.react($0) })
                row.alpha = 0
                group.addSubview(row)
                recentsRow = row
            }
            field.becomeFirstResponder()
        }
        menu?.isUserInteractionEnabled = !choosingEmoji
        menu?.accessibilityElementsHidden = choosingEmoji
        let changes = {
            self.place()
            self.menu?.alpha = self.choosingEmoji ? 0 : 1
            self.recentsRow?.alpha = 1
            leaving?.alpha = 0
        }
        if reduceMotion {
            changes()
            leaving?.removeFromSuperview()
            return
        }
        MenuMotion.spring(0.4, bounce: 0.25, velocity: 1, changes) { _ in leaving?.removeFromSuperview() }
    }

    @objc private func emojiTyped(_ field: UITextField) {
        guard let emoji = field.text?.map(String.init).first(where: MessageContent.isEmoji) else { field.text = ""; return }
        field.text = ""
        react(emoji)
    }

    private func react(_ emoji: String) {
        guard message.canReact, MessageContent.isEmoji(emoji) else { return }
        if !TimelineReaction.choices.contains(emoji) {
            UserDefaults.standard.set(([emoji] + recents.filter { $0 != emoji }).prefix(6).joined(separator: ","), forKey: Self.recentsKey)
        }
        context.react(emoji)
        dismiss(nil)
    }

    @objc private func tappedOutside() {
        dismiss(nil)
    }

    @objc private func dragged(_ pan: UIPanGestureRecognizer) {
        let moved = pan.translation(in: self)
        if pan.state == .ended, hypot(moved.x, moved.y) >= 30 { dismiss(nil) }
    }

    // The bubble is a picture taken at the press; in a new appearance it would stay in the old one.
    private func styleChanged() {
        guard entered, let style = window?.traitCollection.userInterfaceStyle, style != self.style else { return }
        dismiss(nil)
    }

    @objc private func keyboardWillChange(_ note: Notification) {
        guard entered, !dismissing, let info = note.userInfo, let screen = window?.windowScene?.screen,
              let frame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let height = max(0, screen.bounds.height - frame.minY)
        guard height != keyboardHeight else { return }
        keyboardHeight = height
        let duration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        let curve = info[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? UInt(UIView.AnimationCurve.easeInOut.rawValue)
        MenuMotion.curve(duration, UIView.AnimationOptions(rawValue: curve << 16)) { [self] in place() }
    }
}

private extension CGAffineTransform {
    // Scales around `point`, given from the view's centre.
    static func scale(_ scale: CGFloat, about point: CGPoint) -> CGAffineTransform {
        CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: point.x * (1 - scale), ty: point.y * (1 - scale))
    }
}

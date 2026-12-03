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
        let view = MessageActionsView(context: context, frame: window.bounds, safeArea: window.safeAreaInsets, traits: window.traitCollection)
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
        overlay.presenter = presenter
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
        let menuHeight: CGFloat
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
    private static let shortestMenu: CGFloat = 88
    private static let liftScale: CGFloat = 1.03
    private static let menuStartScale: CGFloat = 0.2
    private static let menuStartOpacity: CGFloat = 0.3

    var willDismiss: (MessageAction.Kind?) -> Bool = { _ in false }
    var finish: (MessageAction?) -> Void = { _ in }
    weak var presenter: UIViewController?
    private var context: MessageActionsContext
    private let safeArea: UIEdgeInsets
    private let openedSize: CGSize
    // Where a bubble may be, across the screen.
    private var column: CGRect { bounds.inset(by: UIEdgeInsets(top: 0, left: safeArea.left + 16, bottom: 0, right: safeArea.right + 16)) }
    private let blur = BlurScrimView()
    private let dismissTarget = UIView()
    private let group = PassThroughView()
    private var pill: ReactionStrip?
    private let reason = UILabel()
    private var menu: MessageActionMenuView?
    private var snapshots: [Snapshot] = []
    private var stage = Stage.source
    private var entered = false
    // Set before the keyboard can come back, so the layout stops following it.
    private var dismissing = false
    // While the emoji sheet is up, its search field moves the keyboard and its presentation changes traits.
    private var picker: EmojiPickerSheet?
    private var keyboardHeight: CGFloat = 0
    private var style = UIUserInterfaceStyle.unspecified
    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }
    private var message: TimelineMessage { context.message }
    private var selected: Set<String> { Set(message.reactions.filter(\.isSelected).map(\.emoji)) }

    init(context: MessageActionsContext, frame: CGRect, safeArea: UIEdgeInsets, traits: UITraitCollection) {
        self.context = context
        self.safeArea = safeArea
        openedSize = frame.size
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
        buildGroup(traits: traits)
        snapshots.append(makeSnapshot(context.bubble, frame: context.bubbleFrame, shadow: context.bubbleShape))
        if let reactions = context.reactions { snapshots.append(makeSnapshot(reactions, frame: context.reactionsFrame, shadow: nil)) }
        let menu = MessageActionMenuView(context.actions, widest: column.width, traits: traits) { [weak self] in self?.dismiss($0) }
        menu.alpha = Self.menuStartOpacity
        addSubview(menu)
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.require(toFail: menu.scroller.panGestureRecognizer)
        addGestureRecognizer(drag)
        self.menu = menu
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChange(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(quickReactionsChanged),
                                               name: ReactionEmojiMemory.quickReactionsChanged, object: nil)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: MessageActionsView, _: UITraitCollection) in view.styleChanged() }
        place()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func buildGroup(traits: UITraitCollection) {
        group.alpha = 0
        addSubview(group)
        // A placeholder is a notice, not content: nothing to react to.
        guard !message.showsPlaceholder else { return }
        let pill = makePill()
        group.addSubview(pill)
        self.pill = pill
        guard let text = message.reactionUnavailableReason else { return }
        reason.text = text
        reason.numberOfLines = 0
        reason.font = .preferredFont(forTextStyle: .caption1, compatibleWith: traits)
        reason.textColor = .secondaryLabel
        reason.textAlignment = .center
        reason.accessibilityIdentifier = "reactionUnavailableReason"
        group.addSubview(reason)
    }

    // Its buttons wait below the capsule until `enter` slides them in.
    private func makePill() -> ReactionStrip {
        let pill = ReactionStrip(TimelineReaction.choices, selected: selected, enabled: message.canReact, height: Self.pillHeight,
                                 react: { [weak self] in self?.react($0) }, more: { [weak self] in self?.openPicker() })
        pill.accessibilityIdentifier = "reactionStrip"
        pill.alpha = message.canReact ? 1 : 0.45
        for button in pill.buttons where !entered {
            button.transform = CGAffineTransform(translationX: 0, y: 24)
            button.alpha = 0
        }
        return pill
    }

    // The quick reactions editor saved over the sheet: the strip behind it takes the new set where it stands.
    @objc private func quickReactionsChanged() {
        guard let old = pill, !dismissing else { return }
        let pill = makePill()
        pill.frame = old.frame
        group.insertSubview(pill, aboveSubview: old)
        old.removeFromSuperview()
        self.pill = pill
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

    // The bubble shrinks before the menu scrolls.
    private func layout() -> Layout {
        let header = group.bounds.height == 0 ? 0 : group.bounds.height + Self.gap
        let block = context.reactions == nil ? context.bubbleFrame : context.bubbleFrame.union(context.reactionsFrame)
        let top = safeArea.top + 8
        let bottom = bounds.height - max(safeArea.bottom, keyboardHeight) - 8
        let room = bottom - top - header - Self.gap
        let wholeMenu = menu?.contentHeight ?? 0
        let smallest = min(0.3, max(0.1, (room - Self.shortestMenu) / block.height))
        let fitScale = min(1, max(smallest, (room - wholeMenu) / block.height))
        let menuHeight = min(wholeMenu, max(Self.shortestMenu, room - block.height * fitScale))
        let height = header + block.height * fitScale + Self.gap + menuHeight
        let groupTop = min(max(top, block.minY - header), max(top, bottom - height))
        let bubbleTop = groupTop + header
        return Layout(block: block, fitScale: fitScale, groupTop: groupTop, bubbleTop: bubbleTop,
                      menuTop: bubbleTop + block.height * fitScale + Self.gap, menuHeight: menuHeight)
    }

    // Puts every moving part where the stage and the layout want it; inside an animation block, that moves them.
    private func place() {
        let width = column.width
        var groupHeight: CGFloat = 0
        UIView.performWithoutAnimation { groupHeight = arrangeGroup(width: width) }
        group.bounds = CGRect(x: 0, y: 0, width: width, height: groupHeight)
        let layout = layout()
        let ride: CGFloat = switch stage {
        case .source: layout.block.minY - layout.bubbleTop
        case .open, .closing(.none): 0
        case .closing(.some(let moved)): layout.block.minY + moved.height - layout.bubbleTop
        }
        group.center = CGPoint(x: column.midX, y: layout.groupTop + groupHeight / 2)
        group.transform = CGAffineTransform(translationX: 0, y: ride)
        for snapshot in snapshots {
            snapshot.mover.transform = transform(of: snapshot, layout: layout)
            snapshot.mover.alpha = stage == .closing(nil) ? 0 : 1
        }
        guard let menu else { return }
        let outgoing = message.isOutgoing
        menu.bounds.size.height = layout.menuHeight
        let size = menu.bounds.size
        menu.center = CGPoint(x: outgoing ? column.maxX - size.width / 2 : column.minX + size.width / 2, y: layout.menuTop + size.height / 2)
        let corner = CGPoint(x: (outgoing ? 1 : -1) * size.width / 2, y: -size.height / 2)
        let menuTop: CGFloat = switch stage {
        case .source: layout.block.maxY + Self.gap
        case .open, .closing(.none): layout.menuTop
        case .closing(.some(let moved)): layout.block.maxY + moved.height + Self.gap
        }
        let scale = stage != .open ? Self.menuStartScale : 1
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

    // Stacks the pill and the reason 6 points apart against the bubble's side; returns the height.
    private func arrangeGroup(width: CGFloat) -> CGFloat {
        guard let pill else { return 0 }
        pill.frame.origin = CGPoint(x: message.isOutgoing ? width - pill.bounds.width : 0, y: 0)
        guard reason.superview != nil else { return pill.bounds.height }
        let text = reason.sizeThatFits(CGSize(width: width - 24, height: .greatestFiniteMagnitude))
        reason.frame = CGRect(x: message.isOutgoing ? width - text.width - 24 : 0, y: pill.bounds.height + 6, width: text.width + 24, height: text.height)
        return reason.frame.maxY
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
        menu?.scroller.flashScrollIndicators()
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
        if let picker, picker.presentingViewController != nil, !picker.isBeingDismissed { picker.dismiss(animated: false) }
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

    // The window's topmost view controller presents the sheet over this overlay, which stays up behind it.
    private func openPicker() {
        guard message.canReact, picker == nil, !dismissing, var top = presenter ?? window?.rootViewController else { return }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        let reacted = message.reactions.map(\.emoji)
        let sheet = EmojiPickerSheet(onMessage: reacted, selected: selected) { [weak self] in self?.react($0) }
        sheet.cancel = { [weak self] in self?.dismiss(nil) }
        picker = sheet
        accessibilityViewIsModal = false
        accessibilityElementsHidden = true
        top.present(sheet, animated: true)
    }

    private func react(_ emoji: String) {
        guard message.canReact, MessageContent.isEmoji(emoji) else { return }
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

    // Everything is placed for the size and safe area the menu opened with.
    override func layoutSubviews() {
        super.layoutSubviews()
        if entered, picker == nil, bounds.size != openedSize { dismiss(nil) }
    }

    // The bubble is a picture taken at the press; in a new appearance it would stay in the old one.
    private func styleChanged() {
        guard entered, picker == nil, let style = window?.traitCollection.userInterfaceStyle, style != self.style else { return }
        dismiss(nil)
    }

    @objc private func keyboardWillChange(_ note: Notification) {
        guard entered, !dismissing, picker == nil, let info = note.userInfo, let screen = window?.windowScene?.screen,
              let frame = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let height = max(0, screen.bounds.height - frame.minY)
        guard height != keyboardHeight else { return }
        keyboardHeight = height
        let duration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        let curve = info[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? UInt(UIView.AnimationCurve.easeInOut.rawValue)
        MenuMotion.curve(duration, UIView.AnimationOptions(rawValue: curve << 16)) { [self] in place() }
    }
}

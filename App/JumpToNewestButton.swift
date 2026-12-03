import SwiftUI
import UIKit

// Rides the composer's top edge, or sits above the keyboard while search hides the composer. The host is the button and
// room for the unread badge across its top edge, and ignores touches while hidden, so the timeline gets them.
@MainActor final class JumpToNewestControl {
    static let side: CGFloat = 44
    fileprivate static let badgeRoom: CGFloat = 12

    private let state = JumpToNewestState()
    private lazy var host: UIHostingController<JumpToNewestButton> = UIHostingController(rootView: JumpToNewestButton(state: state) { [weak self] shown in
        self?.host.view.isUserInteractionEnabled = shown
    })
    private var aboveComposer: NSLayoutConstraint?
    private var aboveKeyboard: NSLayoutConstraint?
    private var trailing: NSLayoutConstraint?

    var isShown: Bool { state.isShown }

    func install(in parent: UIViewController, container: UIView, riding composer: UIView, action: @escaping () -> Void) {
        state.action = action
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.isUserInteractionEnabled = false
        parent.addChild(host)
        container.insertSubview(host.view, belowSubview: composer)
        let above = host.view.bottomAnchor.constraint(equalTo: composer.topAnchor)
        aboveComposer = above
        aboveKeyboard = host.view.bottomAnchor.constraint(equalTo: container.keyboardLayoutGuide.topAnchor, constant: -8)
        let trailing = host.view.trailingAnchor.constraint(equalTo: composer.trailingAnchor, constant: -ComposerSideMargins().trailing)
        self.trailing = trailing
        NSLayoutConstraint.activate([
            above, trailing,
            host.view.widthAnchor.constraint(equalToConstant: Self.side),
            host.view.heightAnchor.constraint(equalToConstant: Self.side + Self.badgeRoom),
        ])
        host.didMove(toParent: parent)
    }

    // The composer's trailing margin, so the circle lines up with its edge. Laid out at once, so inside the keyboard's
    // animation the circle moves with it.
    func alignTrailing(_ margin: CGFloat, in container: UIView) {
        guard let trailing, abs(trailing.constant + margin) > 0.5 else { return }
        trailing.constant = -margin
        container.layoutIfNeeded()
    }

    func ridesComposer(_ rides: Bool) {
        guard aboveComposer?.isActive != rides else { return }
        aboveComposer?.isActive = rides
        aboveKeyboard?.isActive = !rides
    }

    func show(_ shown: Bool, ifUnread: Bool) {
        if shown != state.shown { state.shown = shown }
        if ifUnread != state.shownIfUnread { state.shownIfUnread = ifUnread }
    }

    func countsUnread(of chat: OpenChatUnread?) {
        if chat !== state.unread { state.unread = chat }
    }
}

// The count changes with every message read, so only the button's own view reads it.
@MainActor @Observable final class JumpToNewestState {
    var shown = false
    var shownIfUnread = false
    var unread: OpenChatUnread?
    @ObservationIgnored var action: () -> Void = {}

    var unreadCount: Int { unread?.count ?? 0 }
    var isShown: Bool { shown || shownIfUnread && unreadCount > 0 }
}

private struct JumpToNewestButton: View {
    let state: JumpToNewestState
    let onShown: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let count = state.unreadCount
        ZStack {
            if state.isShown {
                Button { state.action() } label: {
                    Image(systemName: "chevron.down").font(.system(size: 17, weight: .semibold))
                }
                .buttonStyle(CircularGlassButtonStyle(diameter: JumpToNewestControl.side, tinted: false))
                .accessibilityLabel("Scroll to Newest Message")
                .accessibilityValue(count > 0 ? "\(count) unread \(count == 1 ? "message" : "messages")" : "")
                .accessibilityIdentifier("jumpToNewest")
                .overlay(alignment: .top) {
                    if count > 0 { JumpToNewestBadge(count: count).frame(height: 0) }
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .frame(width: JumpToNewestControl.side, height: JumpToNewestControl.side)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.easeOut(duration: 0.2), value: state.isShown)
        .onChange(of: state.isShown) { _, shown in onShown(shown) }
    }
}

// The chat list's pill, smaller, as it may not cover the arrow at any text size.
private struct JumpToNewestBadge: View {
    let count: Int

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.caption2.weight(.semibold)).monospacedDigit()
            .foregroundStyle(Color(platform: AccentTheme.current.bubbleText))
            .lineLimit(1)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(Color(platform: AccentTheme.current.bubble), in: Capsule())
            .fixedSize()
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

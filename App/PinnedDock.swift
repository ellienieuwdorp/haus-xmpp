import MessageStore
import SwiftUI

// The pinned chats as avatars standing on the bottom bar. A tap opens a pin. A press lifts it at once for a drag that
// reorders, and dropping it away from the dock puts it back; holding it still enters the jiggle state, where minus
// badges unpin and an Add tile pins another chat.
struct PinnedDock: View {
    @Bindable var model: AppModel
    let pins: [ChatSummary]
    @Binding var isEditing: Bool
    // Read at tap time: while the list still moves, a tap on a pin is swallowed instead of opening it.
    let listIsMoving: @MainActor () -> Bool
    let open: (String) -> Void
    let add: () -> Void
    let touched: () -> Void

    @State private var lift: PinLift?
    @State private var holding: Task<Void, Never>?
    @State private var lifts = 0
    @State private var liftEnded: ContinuousClock.Instant?
    @State private var width: CGFloat = 0
    @State private var offset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let liftDelay = 0.28
    static let holdDelay: Duration = .milliseconds(220)

    private var showsAdd: Bool { isEditing && pins.count < PinLimit.max }
    private var arrangement: PinnedDockLayout.Arrangement { PinnedDockLayout.arrangement(tileCount: pins.count + (showsAdd ? 1 : 0)) }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: PinnedDockLayout.spacing) {
                    ForEach(Array(pins.enumerated()), id: \.element.id) { index, chat in tile(chat, index: index) }
                    if showsAdd { AddPinTile(action: add).transition(.opacity) }
                }
                .padding(.horizontal, PinnedDockLayout.edgeInset)
                .padding(.vertical, 8)
                // Fewer pins than fit stand centred; more scroll from the leading edge.
                .frame(minWidth: width)
                .animation(reduceMotion ? nil : .snappy, value: pins.map(\.id))
            }
            .scrollIndicators(.hidden)
            .scrollDisabled(arrangement == .centred || lift != nil)
            // A lifted pin can leave the row while it is dragged.
            .scrollClipDisabled()
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, value in offset = value }
            .overlay(alignment: .topLeading) { marker(leading: true, proxy: proxy) }
            .overlay(alignment: .topTrailing) { marker(leading: false, proxy: proxy) }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .sensoryFeedback(.impact(weight: .medium), trigger: lifts)
        .sensoryFeedback(.impact(weight: .heavy), trigger: isEditing) { !$0 && $1 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pinned chats")
        .accessibilityIdentifier("pinnedDock")
    }

    private var dropTarget: Int? {
        guard let lift, lift.moved, abs(lift.translation.height) <= PinnedDockLayout.dropOutsideDistance else { return nil }
        return PinnedDockLayout.dropIndex(from: lift.from, translation: lift.translation.width, count: pins.count)
    }

    private func tile(_ chat: ChatSummary, index: Int) -> some View {
        let isLifted = lift?.id == chat.id
        let typing = !(model.typing[chat.id] ?? []).isEmpty, blocked = model.isBlocked(chat.id)
        let shift = lift.flatMap { lift in dropTarget.map { PinnedDockLayout.shift(of: index, from: lift.from, to: $0) } } ?? 0
        return PinTile(chat: chat, avatar: model.avatar(for: chat.id), isGroup: model.isGroup(chat.id), isTyping: typing, isBlocked: blocked,
                       isEditing: isEditing, isLifted: isLifted, phase: index) {
            touched()
            Task { await model.unpin(chat.id) }
        }
        .offset(x: isLifted ? lift?.translation.width ?? 0 : shift, y: isLifted ? lift?.translation.height ?? 0 : 0)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: shift)
        .zIndex(isLifted ? 1 : 0)
        // Side by side, because an exclusive composition never hands a tap past the press; `tap` drops the touch that
        // lifted the pin.
        .gesture(press(chat.id, index: index))
        .simultaneousGesture(TapGesture().onEnded { tap(chat.id) })
        .task(id: "\(chat.id)|\(model.session.isReady)") { await model.loadAvatar(for: chat.id) }
        .id(chat.id)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(chat.displayTitle)
        .accessibilityValue(PinnedDockLayout.accessibilityValue(unread: blocked ? 0 : chat.unreadCount, isMuted: chat.notification.isMuted(),
                                                                 isTyping: typing, isBlocked: blocked))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open(chat.id) }
        .accessibilityActions {
            if index > 0 { Button("Move Earlier") { Task { await model.movePin(chat.id, by: -1) } } }
            if index < pins.count - 1 { Button("Move Later") { Task { await model.movePin(chat.id, by: 1) } } }
            Button("Unpin") { Task { await model.unpin(chat.id) } }
            Button("Edit Pins…") { model.openSettings(.pinnedChats) }
        }
        .accessibilityShowsLargeContentViewer()
        .accessibilityIdentifier("pin.\(chat.id)")
    }

    private func press(_ id: String, index: Int) -> some Gesture {
        LongPressGesture(minimumDuration: Self.liftDelay, maximumDistance: 10)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
            .onChanged { value in
                guard case .second(true, let drag) = value else { return }
                if lift?.id != id { begin(id, index: index) }
                guard let drag else { return }
                lift?.translation = drag.translation
                if max(abs(drag.translation.width), abs(drag.translation.height)) > 8 { lift?.moved = true }
            }
            .onEnded { _ in drop() }
    }

    private func begin(_ id: String, index: Int) {
        touched()
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) { lift = PinLift(id: id, from: index) }
        lifts += 1
        holding?.cancel()
        // Still after the lift's delay plus this one: the press becomes a hold, and the dock starts editing.
        holding = Task {
            try? await Task.sleep(for: Self.holdDelay)
            guard !Task.isCancelled, let lift, lift.id == id, !lift.moved, !isEditing else { return }
            withAnimation { isEditing = true }
            AccessibilityNotification.Announcement("Editing pinned chats").post()
        }
    }

    private func drop() {
        holding?.cancel()
        guard let lift else { return }
        liftEnded = .now
        let target = dropTarget
        withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .snappy) { self.lift = nil }
        guard let target, target != lift.from else { return }
        Task { await model.movePins(fromOffsets: IndexSet(integer: lift.from), toOffset: PinnedDockLayout.moveOffset(from: lift.from, to: target)) }
    }

    private func tap(_ id: String) {
        touched()
        // The tap and the press end on the same touch-up, in either order.
        let fromLift = lift != nil || liftEnded.map { ContinuousClock.now - $0 < .milliseconds(400) } == true
        guard !fromLift, !listIsMoving() else { return }
        open(id)
    }

    private func loudUnread(_ chat: ChatSummary) -> Int {
        PinnedDockLayout.loudUnread(chat.unreadCount, isMuted: chat.notification.isMuted(), isBlocked: model.isBlocked(chat.id))
    }

    @ViewBuilder
    private func marker(leading: Bool, proxy: ScrollViewProxy) -> some View {
        let visible = PinnedDockLayout.fullyVisible(count: pins.count, offset: offset, width: width)
        let markers = PinnedDockLayout.edgeMarkers(unread: pins.map { loudUnread($0) },
                                                   visible: visible)
        if arrangement == .carousel, !isEditing, lift == nil, let marker = leading ? markers.leading : markers.trailing,
           pins.indices.contains(marker.target) {
            EdgeMarkerButton(count: marker.unread, leading: leading) {
                withAnimation(reduceMotion ? nil : .snappy) { proxy.scrollTo(pins[marker.target].id, anchor: leading ? .leading : .trailing) }
            }
            // The tab's centre on the avatars' top edge (the row's top padding and the ring's inset), inside the dock: drawing
            // above it would cut the list's fade.
            .padding(.top, 8 + 4 - 12)
        }
    }
}

private struct PinLift: Equatable {
    let id: String
    let from: Int
    var translation: CGSize = .zero
    var moved = false
}

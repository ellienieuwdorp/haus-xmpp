import MessageStore
import SwiftUI

struct ChatListView: View {
    @Bindable var model: AppModel
    @Binding var path: [ChatRoute]
    // The sheet belongs to the root, which closes it for a notification's route and the blocking screens.
    let openSettings: (SettingsPage?) -> Void
    @State private var search = ""
    @State private var searching = false
    @State private var showingNewChat = false
    @State private var showingRestore = false
    @State private var newChatDetent: PresentationDetent = .medium
    @State private var muting: String?
    @State private var choosingMuteEnd: MuteEndRequest?
    @State private var reviewingOwnDevices = false
    // A device not in here brings the card back.
    @State private var ownDevicesLater: Set<String> = []
    @State private var editingPins = false
    @State private var pinsFolded = false
    @State private var addingPin = false
    @State private var barIsVertical = false
    @State private var holdTipShowing = false
    // Preferences aren't observed, so a tip's answer bumps this to read them again.
    @State private var tipsRevision = 0
    // Scrolling is followed outside observation, so a moving list never renders the screen again per frame.
    @State private var scroll = ListScrollTracker()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var searchTerm: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var pins: [ChatSummary] { model.pinnedChats }

    // At accessibility text sizes and beside a vertical bar the pins are rows of a Pinned section instead of a dock.
    private var pinsAsSection: Bool { dynamicTypeSize.isAccessibilitySize || barIsVertical }
    private var dockShows: Bool { !pins.isEmpty && !pinsAsSection && !searching && searchTerm.isEmpty }
    private var pinnedSectionShows: Bool { pinsAsSection && !pins.isEmpty && searchTerm.isEmpty }

    // Pinned chats leave the rows only while the dock or the Pinned section holds them; search finds them as rows.
    private var visibleChats: [ChatSummary] {
        guard searchTerm.isEmpty else { return ChatListOrder.sorted(model.chats).filter { $0.matches(searchTerm, accountID: model.accountID) } }
        return dockShows || pinnedSectionShows ? ChatListOrder.unpinned(model.chats) : ChatListOrder.sorted(model.chats)
    }

    private var tips: PinTipsStore { PinTipsStore(account: model.accountID, defaults: model.preferences) }

    private var suggestedPin: ChatSummary? {
        _ = tipsRevision
        guard pins.isEmpty, !searching, searchTerm.isEmpty, !editingPins else { return nil }
        let unpinned = ChatListOrder.unpinned(model.chats)
        guard let id = tips.suggestion(pinCount: 0, unpinned: Set(unpinned.map(\.id))) else { return nil }
        return unpinned.first { $0.id == id }
    }

    private var accountInitial: String? {
        let local = model.accountID.split(separator: "@").first.map(String.init) ?? ""
        return local.isEmpty ? nil : String(local.prefix(1)).uppercased()
    }

    private var showsOwnDeviceReview: Bool {
        searchTerm.isEmpty && model.ownDeviceReview.contains { !ownDevicesLater.contains($0.id) }
    }

    private var listCaption: String? {
        if model.isDemo { return "Sample conversations · stored on this device" }
        #if DEBUG
        if model.isLabAccount { return "Local development lab" }
        #endif
        return nil
    }

    private var signedOutHint: String {
        #if DEBUG
        "Sign in to the local lab, or explore sample conversations."
        #else
        "Sign in to your XMPP account, or explore sample conversations."
        #endif
    }

    var body: some View {
        list
            // The empty states are overlays: swapping the content view would crossfade the title bar and toolbar when
            // the first rows arrive.
            .overlay { emptyState }
            .overlay { if editingPins { editingScrim } }
            .safeAreaBar(edge: .bottom, spacing: 0) { bottomAccessory }
            .navigationTitle("Chats")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $search, isPresented: $searching, prompt: "Search")
            .toolbar { toolbar }
            .navigationDestination(for: ChatRoute.self) { route in
                switch route {
                case .chat(let chatID): ConversationView(model: model, chatID: chatID, routed: { [path = $path] in path.wrappedValue.contains(.chat(chatID)) })
                case .details(let chatID): ChatDetailsView(model: model, chatID: chatID)
                case .encryption(let chatID): EncryptionDetailsView(model: model, chatID: chatID)
                case .groupDetails(let room): GroupDetailsView(model: model, room: room)
                }
            }
            .sheet(isPresented: $showingNewChat) {
                NewChatSheet(model: model, detent: $newChatDetent, cancel: { showingNewChat = false }) { chatID in
                    showingNewChat = false
                    path.append(.chat(chatID))
                }
            }
            .sheet(isPresented: $showingRestore) { RestoreTransferView(model: model).themedRoot() }
            .sheet(isPresented: $reviewingOwnDevices) { OwnDeviceReviewSheet(model: model) }
            .sheet(item: $choosingMuteEnd) { request in MuteUntilSheet(model: model, request: request).themedRoot() }
            .sheet(isPresented: $addingPin) { PinChatPicker(model: model).themedRoot() }
            .pinLimitAlert(isPresented: $model.pinLimitReached, model: model)
            .background { if #available(iOS 27.1, *) { VerticalBarReader(isVertical: $barIsVertical) } }
            .onChange(of: path) { old, new in pathChanged(from: old, to: new) }
            .onChange(of: searching) { _, now in if now { endEditing(); holdTipShowing = false } }
            .onChange(of: dockShows) { _, shows in if shows { showHoldTipIfDue() } else { endEditing() } }
            .onChange(of: pins.count, initial: true) { _, count in if count == 0 { endEditing() } else { showHoldTipIfDue() } }
    }

    private var list: some View {
        List {
            if let listCaption, !model.chats.isEmpty {
                Text(listCaption)
                    .font(.footnote).foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
            }
            if showsOwnDeviceReview {
                OwnDeviceReviewCard(candidates: model.ownDeviceReview,
                                    review: { reviewingOwnDevices = true },
                                    later: { withAnimation { ownDevicesLater.formUnion(model.ownDeviceReview.map(\.id)) } })
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 8, trailing: 12))
            }
            if pinnedSectionShows {
                Section { rows(pins) } header: { PinnedSectionHeader { model.openSettings(.pinnedChats) } }
                Section { rows(visibleChats) } header: { Text("Chats") }
            } else {
                rows(visibleChats)
            }
        }
        .listStyle(.plain)
        // The caption row is shorter than the default 44 pt minimum; the chat rows are taller than any minimum.
        .environment(\.defaultMinListRowHeight, 0)
        .onScrollPhaseChange { _, phase in
            scroll.phase = phase
            if phase == .interacting { holdTipShowing = false }
        }
        .onScrollGeometryChange(for: ListOffset.self) {
            ListOffset(y: $0.contentOffset.y, top: -$0.contentInsets.top, bottomInset: $0.contentInsets.bottom)
        } action: { _, offset in
            scrolled(offset)
        }
    }

    private func rows(_ chats: [ChatSummary]) -> some View {
        ForEach(chats, id: \.listIdentity) { chat in
            Button { path.append(.chat(chat.id)) } label: {
                ChatRow(chat: chat, isGroup: model.isGroup(chat.id), avatar: model.avatar(for: chat.id), typing: model.typing[chat.id],
                        isBlocked: model.isBlocked(chat.id))
            }
            .buttonStyle(.plain)
            .task(id: "\(chat.id)|\(model.session.isReady)") { await model.loadAvatar(for: chat.id) }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            .listRowSeparator(chat.id == chats.last?.id ? .hidden : .automatic, edges: .bottom)
            .accessibilityValue([chat.isPinned ? "Pinned" : nil, chat.notification.isMuted() ? "Muted" : nil].compactMap { $0 }.joined(separator: ", "))
            .accessibilityIdentifier("chat.\(chat.id)")
            .modifier(MuteDialog(model: model, chat: chat, muting: $muting, choosingEnd: $choosingMuteEnd))
            .modifier(ChatRowSwipes(model: model, chat: chat, muting: $muting))
        }
    }

    @ViewBuilder private var emptyState: some View {
        if model.chats.isEmpty {
            // Quiet until storage is read: a signed-in cold start must not flash "no conversations".
            if model.hasLoadedChats {
                ContentUnavailableView {
                    Label("No conversations yet", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text(model.accountID.isEmpty ? signedOutHint : "Tap the compose button to start a conversation.")
                } actions: {
                    if model.accountID.isEmpty {
                        Button("Sign In") { model.signInRequested = true }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("emptySignIn")
                        Button("Explore sample conversations") { Task { await model.loadDemo() } }
                        if model.canRestoreTransfer {
                            Button("Restore from a transfer…") { showingRestore = true }
                                .accessibilityIdentifier("emptyRestoreTransfer")
                        }
                    }
                }
            }
        } else if !searchTerm.isEmpty, visibleChats.isEmpty {
            ContentUnavailableView.search(text: searchTerm)
        }
    }

    // Editing pins dims the list and makes it inert: a tap or a drag on it ends editing instead.
    private var editingScrim: some View {
        Color(.systemBackground).opacity(0.55)
            .contentShape(Rectangle())
            .onTapGesture { endEditing() }
            .gesture(DragGesture(minimumDistance: 4).onChanged { _ in endEditing() })
            .accessibilityHidden(true)
    }

    @ViewBuilder private var bottomAccessory: some View {
        if dockShows, !pinsFolded {
            PinnedDock(model: model, pins: pins, isEditing: $editingPins, listIsMoving: { [scroll] in scroll.isMoving },
                       open: { chatID in endEditing(); path.append(.chat(chatID)) },
                       add: { addingPin = true }, touched: { holdTipShowing = false })
                // Hung from a zero-height line on the dock's top edge, so the tip stands above the pins at any text size.
                .overlay(alignment: .top) {
                    Color.clear.frame(height: 0).overlay(alignment: .bottom) {
                        if holdTipShowing {
                            PinHoldTip { holdTipShowing = false }.fixedSize(horizontal: false, vertical: true).padding(.bottom, 4)
                                .transition(.opacity)
                        }
                    }
                }
                .background(alignment: .top) { DockBand() }
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        } else if let chat = suggestedPin {
            PinSuggestionCard(chat: chat, avatar: model.avatar(for: chat.id), isGroup: model.isGroup(chat.id)) {
                finishSuggestion()
            } pin: {
                finishSuggestion()
                Task { _ = await model.pin(chat.id) }
            }
            .transition(.opacity)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            // The bar's own backing is a capsule around a custom label; the style draws the bar's 44 pt circle.
            Button { openSettings(nil) } label: {
                ChatAvatar(key: model.accountID, name: accountInitial ?? "", image: model.avatars[model.accountID], size: 36)
                    .overlay(alignment: .topTrailing) {
                        if !model.ownDeviceReview.isEmpty {
                            Circle().fill(.orange).frame(width: 10, height: 10)
                                .overlay { Circle().strokeBorder(.background, lineWidth: 1.5) }
                        }
                    }
            }
            .buttonStyle(CircularGlassButtonStyle(diameter: 44, tinted: false))
            .accessibilityLabel("Settings")
            .accessibilityValue(model.ownDeviceReview.isEmpty ? "" : "Devices need review")
            .accessibilityIdentifier("Settings")
        }
        .sharedBackgroundVisibility(.hidden)
        if model.isSettlingConnection || model.isCatchingUp {
            ToolbarItem(placement: .topBarTrailing) {
                ProgressView().controlSize(.small).accessibilityLabel(model.isCatchingUp ? "Catching up" : "Connecting")
            }
            .sharedBackgroundVisibility(.hidden)
            .keptInBar()
        } else if model.connectionNeedsAttention {
            ToolbarItem(placement: .topBarTrailing) {
                Button { openSettings(.account) } label: { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }
                    .accessibilityLabel("Encryption setup needs attention")
            }
            .keptInBar()
        }
        DefaultToolbarItem(kind: .search, placement: .bottomBar)
        ToolbarSpacer(.flexible, placement: .bottomBar)
        if dockShows, pinsFolded {
            ToolbarItem(placement: .bottomBar) { PinnedCapsule(model: model, pins: pins) { unfold() } }
                .keptInBar()
        }
        ToolbarItem(placement: .bottomBar) { composeOrDone }
            .sharedBackgroundVisibility(.hidden)
            .keptInBar()
    }

    // Compose turns into Done while pins are edited, in the same 50 pt circle.
    @ViewBuilder private var composeOrDone: some View {
        if editingPins {
            Button { endEditing() } label: { Image(systemName: "checkmark").font(.title3.weight(.semibold)) }
                .buttonStyle(CircularGlassButtonStyle(diameter: 50))
                .accessibilityLabel("Done")
                .accessibilityIdentifier("pinsDone")
        } else {
            // A fixed glass circle: the bar's automatic shape is a capsule on iOS 27.
            Button { newChatDetent = .medium; showingNewChat = true } label: {
                // The pencil tip extends the glyph's box upward; the offset centres the square on the circle.
                Image(systemName: "square.and.pencil").font(.title3.weight(.medium)).offset(x: 0.5, y: -1.5)
            }
            .buttonStyle(CircularGlassButtonStyle(diameter: 50, tinted: false))
            .accessibilityLabel("New conversation")
            .accessibilityIdentifier("newConversation")
            .disabled(model.accountID.isEmpty)
        }
    }

    private func scrolled(_ offset: ListOffset) {
        scroll.fold.scrolled(to: offset.y, top: offset.top, bottomInset: offset.bottomInset, byPerson: scroll.isPersonal)
        guard scroll.fold.isFolded != pinsFolded, !editingPins else { return }
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy) { pinsFolded = scroll.fold.isFolded }
    }

    private func unfold() {
        scroll.fold.unfold()
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy) { pinsFolded = false }
    }

    private func endEditing() {
        guard editingPins else { return }
        withAnimation { editingPins = false }
        AccessibilityNotification.Announcement("Done editing pinned chats").post()
    }

    // Opening a chat ends editing; an unpinned chat opened at zero pins counts towards the suggestion card.
    private func pathChanged(from old: [ChatRoute], to new: [ChatRoute]) {
        guard !new.isEmpty else { showHoldTipIfDue(); return }
        endEditing()
        holdTipShowing = false
        if pins.isEmpty, case .chat(let chatID)? = new.first, old.first != new.first { tips.recordOpen(chatID) }
    }

    // Shown once ever: it counts as seen the moment it appears, and stays until the next touch.
    private func showHoldTipIfDue() {
        guard path.isEmpty, dockShows, !pinsFolded, !holdTipShowing, tips.showsHoldTip(pinCount: pins.count) else { return }
        tips.finishHoldTip()
        withAnimation { holdTipShowing = true }
    }

    private func finishSuggestion() {
        tips.finishSuggestion()
        withAnimation { tipsRevision += 1 }
    }
}

private struct ListOffset: Equatable {
    let y: CGFloat
    let top: CGFloat
    let bottomInset: CGFloat
}

// Read when a pin is tapped and as the list scrolls; never observed.
@MainActor private final class ListScrollTracker {
    var fold = DockFold()
    var phase: ScrollPhase = .idle
    var isMoving: Bool { phase.isScrolling }
    var isPersonal: Bool { phase == .interacting || phase == .decelerating }
}

private extension ToolbarContent {
    // Compose and connection status: iOS 27 sends lower-priority items to the overflow menu first.
    @ToolbarContentBuilder func keptInBar() -> some ToolbarContent {
        if #available(iOS 27, *) { visibilityPriority(.high) } else { self }
    }
}

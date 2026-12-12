import SwiftUI

// A zero-sized view of its own, so following sheets, alerts and routes never reruns a pane.
struct MacWindowPresenter: View {
    @Bindable var model: AppModel
    let window: MacWindowState

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .alert("Something needs attention", isPresented: Binding(
                get: { model.error != nil }, set: { if !$0 { model.error = nil } }
            )) {
                Button("OK") { model.error = nil }
            } message: { Text(model.error ?? "") }
            .background { if !model.showsBlockingScreen { MacChatsPresenter(model: model, window: window) } }
            #if DEBUG
            .modifier(MacDebugPresentation(model: model, window: window))
            .background(MacUnobtrusive.Anchor())
            #endif
    }
}

// Gone while a transfer, upgrade or key-recovery screen replaces the split view: a sheet open then closes, and a
// notification's route waits until the chats are back.
private struct MacChatsPresenter: View {
    @Bindable var model: AppModel
    @Bindable var window: MacWindowState

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            // A Block or Report from the sidebar's menu or the Chat menu; here, so it shows with the sidebar collapsed
            // too.
            .blockConfirmation(model: model, request: $window.blockRequest)
            .onChange(of: model.accountID) { _, _ in
                window.selection = nil
                window.inspectorShown = false
                window.chatSearch = ""
                window.muteEndRequest = nil
            }
            // A declined message request leaves the window with its row.
            .onChange(of: model.chats.map(\.id)) { old, new in
                guard let selection = window.selection, old.contains(selection), !new.contains(selection) else { return }
                window.selection = nil
            }
            .onChange(of: window.selection) { previous, selection in
                if let previous { model.closeChat(previous) }
                // Pages of the chat just left; a route that also chose the new chat has already pushed its own.
                window.inspectorPath.removeAll { !Self.route($0, isFor: selection) }
            }
            .onChange(of: model.notificationRoute, initial: true) { _, route in
                guard let route else { return }
                model.consumeNotificationRoute(route.id)
                guard route.accountID == model.accountID else { return }
                window.showingAccount = false
                window.selection = route.chatID
            }
            .onChange(of: model.requestedRoute) { _, route in
                guard let route else { return }
                model.requestedRoute = nil
                switch route {
                case .chat(let chatID): window.selection = chatID
                case .details(let chatID), .encryption(let chatID), .groupDetails(let chatID), .media(let chatID):
                    window.selection = chatID
                    window.inspectorShown = true
                    window.inspectorPath = route == .details(chatID) ? [] : [route]
                }
            }
            .onChange(of: model.signInRequested) { _, requested in
                guard requested else { return }
                model.signInRequested = false
                window.accountStartsWithSignIn = true
                window.showingAccount = true
            }
            .alert("Transfer restored", isPresented: $model.transferRestored) {
                Button("OK") {}
            } message: {
                Text("Your chats are here. To finish the move, open Haus XMPP on the other device and choose Delete Data.")
            }
            .sheet(isPresented: $window.showingAccount, onDismiss: { window.accountStartsWithSignIn = false }) {
                MacAccountSheet(model: model, startsWithSignIn: window.accountStartsWithSignIn)
            }
            .sheet(isPresented: $window.showingRestore) { RestoreTransferView(model: model).themedRoot() }
            .sheet(isPresented: $window.showingNewChat) {
                NewChatView(model: model) { chatID in
                    window.showingNewChat = false
                    window.selection = chatID
                }
                .id(model.accountID)
                .frame(minWidth: 420, idealWidth: 460, minHeight: 420, idealHeight: 520)
                .themedRoot()
            }
            .sheet(isPresented: $window.reviewingOwnDevices) {
                OwnDeviceReviewSheet(model: model)
                    .frame(minWidth: 480, idealWidth: 520, minHeight: 520, idealHeight: 640)
                    .themedRoot()
            }
            .sheet(item: $window.muteEndRequest) { request in MuteUntilSheet(model: model, request: request).themedRoot() }
    }

    private static func route(_ route: ChatRoute, isFor chatID: String?) -> Bool {
        switch route {
        case .chat(let id), .details(let id), .encryption(let id), .groupDetails(let id), .media(let id): id == chatID
        }
    }
}

// A signed-in account's page; otherwise the sign-in form, which signing out from the page or its Sign in again turn
// it into.
private struct MacAccountSheet: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var signingIn: Bool

    init(model: AppModel, startsWithSignIn: Bool) {
        self.model = model
        _signingIn = State(initialValue: startsWithSignIn)
    }

    var body: some View {
        if !signingIn, !model.accountID.isEmpty, !model.isDemo {
            NavigationStack {
                AccountView(model: model) { signingIn = true }
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
                    .settingsDestinations(model: model) {}
            }
            .labelStyle(.listRow)
            .frame(minWidth: 460, idealWidth: 480, minHeight: 480, idealHeight: 560)
            .modelErrorAlert(model)
            .allowsQuitWhileOpen()
            .themedRoot()
        } else {
            SignInView(model: model)
                .frame(minWidth: 440, idealWidth: 460, minHeight: 460, idealHeight: 520)
                .themedRoot()
                // The first attempt selects the account before it connects; the form stays for its outcome.
                .onAppear { signingIn = true }
        }
    }
}

struct MacDetailPane: View {
    let model: AppModel
    let window: MacWindowState

    var body: some View {
        if let chatID = window.selection {
            MacConversationView(model: model, chatID: chatID)
                .id(chatID)
        } else {
            ContentUnavailableView {
                Label(model.chats.isEmpty ? "No conversations yet" : "No chat selected", systemImage: "bubble.left.and.bubble.right")
            } description: {
                if model.hasLoadedChats, model.chats.isEmpty {
                    if model.accountID.isEmpty { Text("Sign in to your XMPP account, or explore sample conversations.") }
                } else {
                    Text("Choose a chat in the sidebar.")
                }
            } actions: {
                if model.hasLoadedChats, model.chats.isEmpty, !model.accountID.isEmpty {
                    Button("New Chat") { window.showingNewChat = true }.buttonStyle(.borderedProminent)
                } else if model.hasLoadedChats, model.chats.isEmpty {
                    Button("Sign In…") { window.showingAccount = true }
                        .buttonStyle(.borderedProminent)
                    Button("Explore Sample Conversations") { Task { await model.loadDemo() } }
                    if model.canRestoreTransfer { Button("Restore from a Transfer…") { window.showingRestore = true } }
                }
            }
        }
    }
}

// Kept in the closed column, so the details open again with nothing to build.
struct MacInspectorPane: View {
    let model: AppModel
    @Bindable var window: MacWindowState
    let presence: MacColumnPresence

    var body: some View {
        if let chatID = window.selection, presence.onScreen || presence.shownChat == chatID {
            MacChatInspector(model: model, chatID: chatID, path: $window.inspectorPath)
                .environment(\.chatDetailsOnScreen, presence.onScreen)
                .id(chatID)
        }
    }
}

struct MacChatInspector: View {
    @Bindable var model: AppModel
    let chatID: String
    @Binding var path: [ChatRoute]

    var body: some View {
        NavigationStack(path: $path) {
            ChatDetailsView(model: model, chatID: chatID)
                .navigationDestination(for: ChatRoute.self) { route in
                    switch route {
                    case .encryption(let chatID): EncryptionDetailsView(model: model, chatID: chatID).macInspectorPage("Devices & Encryption")
                    case .groupDetails(let room): GroupDetailsView(model: model, room: room).macInspectorPage("Group details")
                    case .media(let chatID): MacChatMediaPage(model: model, chatID: chatID)
                    // The conversation is already the split view's content; details never link back to it.
                    case .chat, .details: EmptyView()
                    }
                }
        }
        .labelStyle(.listRow)
    }
}

// Its own Back button: the system's sits in the toolbar's leading area beside the conversation's title, where it reads
// as the conversation's own.
struct MacInspectorHeader: View {
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 6) {
            Button { dismiss() } label: { Label("Back", systemImage: "chevron.left").labelStyle(.iconOnly) }
                .buttonStyle(.borderless)
                .help("Back")
            Text(title).font(.headline).lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }
}

extension View {
    func macInspectorPage(_ title: String) -> some View {
        navigationBarBackButtonHidden()
            .safeAreaInset(edge: .top, spacing: 0) { MacInspectorHeader(title: title).background(.bar) }
    }
}

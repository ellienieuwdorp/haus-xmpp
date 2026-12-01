import SwiftUI

struct RootView: View {
    @Bindable var model: AppModel
    @State private var chatPath: [ChatRoute] = []
    @State private var chatDetails: ChatDetailsRequest?
    // Kept until the sheet has gone, not cleared as it starts to leave.
    @State private var chatBehindDetails: String?
    @State private var showingConnection = false
    @State private var showingSettings = false
    @State private var settingsPath: [SettingsPage] = []
    // Sign-in over the Settings sheet, which a sheet on the chats cannot cover.
    @State private var settingsSignIn = false
    @State private var accountBeforeSignIn = ""
    // Settings waits for a chat's details sheet to leave: one sheet cannot present while another is going.
    @State private var settingsAfterDetails = false

    var body: some View {
        if model.transferState == .none, model.upgradeState == .none, model.keyRecovery == nil {
            chats
        } else {
            Group {
                if model.transferState != .none { TransferBlockingView(model: model) }
                else if model.upgradeState != .none { UpgradeBlockingView(model: model) } else { KeyRecoveryView(model: model) }
            }
            // The transfer started from Settings: when the chats come back (a fresh install after Delete Data, or the
            // data taken back), they come back without that sheet, or a chat's details.
            .onAppear { closeSheets(); chatBehindDetails = nil }
            .alert("Something needs attention", isPresented: Binding(
                get: { model.error != nil }, set: { if !$0 { model.error = nil } }
            )) {
                Button("OK") { model.error = nil }
            } message: { Text(model.error ?? "") }
        }
    }

    // A sign-in or the samples land on the chats, as a sign-in from the chats does; Cancel stays in Settings.
    private func leaveSettingsAfterSignIn() {
        if model.accountID != accountBeforeSignIn || model.session.isConnected { showingSettings = false }
    }

    private var chats: some View {
        NavigationStack(path: $chatPath) {
            ChatListView(model: model, path: $chatPath) { page in openSettings(page) }
        }
        .environment(\.chatBehindDetails, chatBehindDetails)
        .id(model.accountID)
        // An Account page left open would show the account that just went.
        .onChange(of: model.accountID) { _, _ in chatPath.removeAll(); settingsPath.removeAll(); chatDetails = nil }
        .onChange(of: model.notificationRoute, initial: true) { _, route in
            guard let route else { return }
            model.consumeNotificationRoute(route.id)
            guard route.accountID == model.accountID else { return }
            closeSheets()
            chatPath = [.chat(route.chatID)]
        }
        // A chat's details and the pages under them open in a sheet over the chat; a chat is pushed.
        .onChange(of: model.requestedRoute) { _, route in
            guard let route else { return }
            model.requestedRoute = nil
            if let details = ChatDetailsRequest(route) {
                chatBehindDetails = details.chatID
                chatDetails = details
            } else {
                chatDetails = nil
                chatPath.append(route)
            }
        }
        .onChange(of: model.settingsRequest) { _, page in
            guard let page else { return }
            model.settingsRequest = nil
            openSettings(page)
        }
        .onChange(of: model.signInRequested) { _, requested in
            guard requested else { return }
            model.signInRequested = false
            chatDetails = nil
            if showingSettings { settingsSignIn = true } else { showingConnection = true }
        }
        .sheet(item: $chatDetails, onDismiss: {
            chatBehindDetails = chatDetails?.chatID
            if settingsAfterDetails { settingsAfterDetails = false; showingSettings = true }
        }) { details in
            ChatDetailsSheet(model: model, request: details).themedRoot()
        }
        .sheet(isPresented: $showingConnection) { SignInView(model: model).themedRoot() }
        .alert("Transfer restored", isPresented: $model.transferRestored) {
            Button("OK") {}
        } message: {
            Text("Your chats are here. To finish the move, open Haus XMPP on the other device and choose Delete Data.")
        }
        .sheet(isPresented: $showingSettings, onDismiss: { settingsPath.removeAll() }) {
            NavigationStack(path: $settingsPath) {
                SettingsView(model: model, path: $settingsPath) { settingsSignIn = true }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showingSettings = false } }
                    }
                    .settingsDestinations(model: model) { settingsSignIn = true }
            }
            .sheet(isPresented: $settingsSignIn, onDismiss: leaveSettingsAfterSignIn) { SignInView(model: model).themedRoot() }
            .onChange(of: settingsSignIn) { _, shown in if shown { accountBeforeSignIn = model.accountID } }
            .modelErrorAlert(model)
            .themedRoot()
        }
        .alert("Something needs attention", isPresented: Binding(
            get: { model.error != nil }, set: { if !$0 { model.error = nil } }
        )) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    // Over Settings already open, the page replaces whatever was pushed.
    private func openSettings(_ page: SettingsPage?) {
        settingsPath = page.map { [$0] } ?? []
        showingConnection = false
        if chatDetails != nil {
            settingsAfterDetails = true
            chatDetails = nil
        } else {
            showingSettings = true
        }
    }

    private func closeSheets() {
        settingsAfterDetails = false
        chatDetails = nil
        showingConnection = false
        settingsSignIn = false
        showingSettings = false
        settingsPath.removeAll()
    }
}

// A shortcut to encryption or group details opens the chat's details with that page already pushed, so Back leads to
// the details and the close button to the chat.
struct ChatDetailsRequest: Identifiable {
    let id = UUID()
    let chatID: String
    let path: [ChatRoute]

    init?(_ route: ChatRoute) {
        switch route {
        case .chat: return nil
        case .details(let chatID), .encryption(let chatID), .groupDetails(let chatID): self.chatID = chatID
        }
        path = route == .details(chatID) ? [] : [route]
    }
}

// The chat stays on screen under the sheet, which keeps its own stack.
struct ChatDetailsSheet: View {
    let model: AppModel
    let chatID: String
    @State private var path: [ChatRoute]
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, request: ChatDetailsRequest) {
        self.model = model
        chatID = request.chatID
        _path = State(initialValue: request.path)
    }

    var body: some View {
        NavigationStack(path: $path) {
            ChatDetailsView(model: model, chatID: chatID)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .close) { dismiss() }
                            .accessibilityIdentifier("closeChatDetails")
                    }
                }
                .navigationDestination(for: ChatRoute.self) { route in
                    switch route {
                    case .encryption(let chatID): EncryptionDetailsView(model: model, chatID: chatID)
                    case .groupDetails(let room): GroupDetailsView(model: model, room: room)
                    // The chat is under the sheet; its details never link back to it.
                    case .chat, .details: EmptyView()
                    }
                }
        }
        .presentationDetents([.large])
    }
}

extension EnvironmentValues {
    // The chat under a details sheet, so it reads nothing meanwhile and opens search only once the sheet has gone.
    @Entry var chatBehindDetails: String?
}

import SwiftUI

struct RootView: View {
    @Bindable var model: AppModel
    @State private var chatPath: [ChatRoute] = []
    @State private var showingConnection = false
    @State private var showingSettings = false
    @State private var settingsPath: [SettingsPage] = []
    // Sign-in over the Settings sheet, which a sheet on the chats cannot cover.
    @State private var settingsSignIn = false
    @State private var accountBeforeSignIn = ""

    var body: some View {
        if model.transferState == .none, model.upgradeState == .none, model.keyRecovery == nil {
            chats
        } else {
            Group {
                if model.transferState != .none { TransferBlockingView(model: model) }
                else if model.upgradeState != .none { UpgradeBlockingView(model: model) } else { KeyRecoveryView(model: model) }
            }
            // The transfer started from Settings: when the chats come back (a fresh install after Delete Data, or the
            // data taken back), they come back without that sheet, or a chat's pages. The chats are off screen, so
            // nothing watches the path meanwhile: the chat that stayed open under its pages closes here.
            .onAppear {
                closeSheets()
                if let chatID = ChatRoute.chatUnderPages(in: chatPath) { model.closeChat(chatID) }
                chatPath = ChatRoute.withoutPages(chatPath)
                model.coverChat(nil)
            }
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
            ChatListView(model: model, path: $chatPath) { page in
                settingsPath = page.map { [$0] } ?? []
                showingSettings = true
            }
        }
        .environment(\.chatBehindDetails, ChatRoute.chatUnderPages(in: chatPath))
        .id(model.accountID)
        // An Account page left open would show the account that just went.
        .onChange(of: model.accountID) { _, _ in chatPath.removeAll(); settingsPath.removeAll() }
        // A declined message request leaves the screen with its row.
        .onChange(of: model.chats.map(\.id)) { old, new in
            let gone = Set(old).subtracting(new)
            if chatPath.contains(where: { gone.contains($0.chatID) }) { chatPath.removeAll { gone.contains($0.chatID) } }
        }
        // The chat under its pages stays open but off screen; a jump past them and the chat closes it, as leaving the
        // chat itself would.
        .onChange(of: chatPath) { old, new in
            if let chatID = ChatRoute.chatUnderPages(in: old), !new.contains(.chat(chatID)) { model.closeChat(chatID) }
            model.coverChat(ChatRoute.chatUnderPages(in: new))
        }
        .onChange(of: model.notificationRoute, initial: true) { _, route in
            guard let route else { return }
            model.consumeNotificationRoute(route.id)
            guard route.accountID == model.accountID else { return }
            closeSheets()
            chatPath = [.chat(route.chatID)]
        }
        .onChange(of: model.requestedRoute) { _, route in
            guard let route else { return }
            model.requestedRoute = nil
            let path = ChatRoute.path(chatPath, opening: route)
            if path != chatPath { chatPath = path }
        }
        .onChange(of: model.signInRequested) { _, requested in
            guard requested else { return }
            model.signInRequested = false
            if showingSettings { settingsSignIn = true } else { showingConnection = true }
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

    private func closeSheets() {
        showingConnection = false
        settingsSignIn = false
        showingSettings = false
        settingsPath.removeAll()
    }
}

extension EnvironmentValues {
    // The chat under its own pages (details, and the pages they lead to), so it reads nothing meanwhile and opens
    // search only once it is on top again. It stays open there, so the media page's downloads and gallery keep the
    // chat's attachment state.
    @Entry var chatBehindDetails: String?
}

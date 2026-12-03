import SwiftUI

// Pages pushed by value, so the iPhone's Settings sheet can open on Account and pop back to its root when the account
// changes.
enum SettingsPage: Hashable {
    case account, devices, notifications, privacy, blocked, appearance, pinnedChats, about
}

struct SettingsDestinations: ViewModifier {
    @Bindable var model: AppModel
    let signIn: () -> Void

    func body(content: Content) -> some View {
        content.navigationDestination(for: SettingsPage.self) { page in
            switch page {
            case .account: AccountView(model: model, signIn: signIn)
            case .devices: OwnDevicesView(model: model)
            case .notifications: NotificationSettingsView(model: model)
            case .privacy: PrivacySettingsView(model: model)
            case .blocked: BlockedContactsView(model: model)
            case .appearance: AppearanceView()
            case .pinnedChats: PinnedChatsSettingsView(model: model)
            case .about: AboutView()
            }
        }
    }
}

extension View {
    func settingsDestinations(model: AppModel, signIn: @escaping () -> Void) -> some View {
        modifier(SettingsDestinations(model: model, signIn: signIn))
    }
}

// The label of a row that opens a page: a tile, the title, and its current value in secondary text.
struct SettingsLinkLabel: View {
    let title: String
    var value: String?
    var valueColor: Color?
    let systemName: String
    let color: Color

    var body: some View {
        LabeledContent {
            // Explicit: a button row's primary foreground would otherwise reach the value too.
            if let value { Text(value).foregroundStyle(valueColor ?? .secondary) }
        } label: {
            Label { Text(title) } icon: { SettingsIconTile(systemName: systemName, color: color) }
        }
    }
}

struct SettingsIconTile: View {
    let systemName: String
    let color: Color

    var body: some View {
        RoundedRectangle(cornerRadius: IconTileMetrics.radius, style: .continuous)
            .fill(color)
            .frame(width: IconTileMetrics.side, height: IconTileMetrics.side)
            .overlay { Image(systemName: systemName).font(.system(size: IconTileMetrics.glyph, weight: .semibold)).foregroundStyle(.white) }
            .accessibilityHidden(true)
    }
}

enum IconTileMetrics {
    #if os(iOS)
    static let side: CGFloat = 30, radius: CGFloat = 8, glyph: CGFloat = 15
    #else
    static let side: CGFloat = 22, radius: CGFloat = 6, glyph: CGFloat = 12
    #endif
}

extension View {
    // A sheet covers the chats, whose own alert cannot show over it.
    func modelErrorAlert(_ model: AppModel) -> some View {
        alert("Something needs attention", isPresented: Binding(
            get: { model.error != nil }, set: { if !$0 { model.error = nil } }
        )) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
}

extension AppModel {
    func openSettings(_ page: SettingsPage) { settingsRequest = page }

    // Push and banners only mean something for a real account.
    var showsNotificationSettings: Bool {
        #if DEBUG && os(iOS)
        if NotificationHarness.isRequested { return true }
        #elseif DEBUG
        if MacDebugHooks.has("-haus-notification-settings") { return true }
        #endif
        return !accountID.isEmpty && !isDemo
    }
}

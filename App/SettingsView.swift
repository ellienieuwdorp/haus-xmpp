import SwiftUI

// The iPhone's Settings sheet. The Mac splits the same pages into its Settings window's tabs and the account sheet.
struct SettingsView: View {
    @Bindable var model: AppModel
    @Binding var path: [SettingsPage]
    let signIn: () -> Void
    @Environment(\.appearance) private var appearance

    private var notificationsValue: String {
        if model.pushStatus == .notAllowed { return "Not allowed" }
        return model.pushWanted && model.pushStatus != .off ? "On" : "Off"
    }

    var body: some View {
        if model.transferState != .none {
            ContentUnavailableView("Moving to another install", systemImage: "shippingbox",
                                   description: Text("Finish the transfer in the main window."))
        } else {
            settings
        }
    }

    private var settings: some View {
        List {
            Section {
                let signedOut = model.accountID.isEmpty
                Button { if signedOut { signIn() } else { path.append(.account) } } label: {
                    HStack {
                        AccountSummary(model: model, invitesSignIn: true)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(signedOut ? "Opens sign in" : "Opens your account")
                .accessibilityIdentifier(signedOut ? "accountSignIn" : "accountRow")
            }
            Section {
                if model.showsNotificationSettings {
                    NavigationLink(value: SettingsPage.notifications) {
                        SettingsLinkLabel(title: "Notifications", value: notificationsValue, systemName: "bell.fill", color: .red)
                    }
                    .accessibilityIdentifier("notificationsRow")
                }
                NavigationLink(value: SettingsPage.privacy) {
                    SettingsLinkLabel(title: "Privacy", systemName: "hand.raised.fill", color: .blue)
                }
                .accessibilityIdentifier("privacyRow")
                NavigationLink(value: SettingsPage.appearance) {
                    SettingsLinkLabel(title: "Appearance", value: appearance.accent.title, systemName: "paintpalette.fill", color: .indigo)
                }
                .accessibilityIdentifier("appearanceRow")
            }
            PreviousVersionBackupSection(model: model)
            Section {
                NavigationLink(value: SettingsPage.about) {
                    SettingsLinkLabel(title: "About", value: AppInfo.version, systemName: "info", color: .gray)
                }
                .accessibilityIdentifier("aboutRow")
                ContactSupportRow()
            }
            #if DEBUG
            Section("Development") {
                HStack(spacing: 12) {
                    SettingsIconTile(systemName: "tray.and.arrow.down.fill", color: .gray)
                    Text("Received lab messages: \(model.receivedCount)")
                        .accessibilityIdentifier("labReceivedCount")
                }
            }
            #endif
        }
        .navigationTitle("Settings")
    }
}

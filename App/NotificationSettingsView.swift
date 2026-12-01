import MessageStore
import SwiftUI

struct NotificationSettingsView: View {
    @Bindable var model: AppModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        GroupedList {
            Section {
                #if os(iOS)
                Toggle(isOn: Binding(get: { model.pushWanted && ![.off, .notAllowed].contains(model.pushStatus) },
                    set: { on in Task { if on { await model.enableNotifications() } else { await model.disableNotifications() } } })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Push notifications")
                        Text(model.pushStatus.text).font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("pushStatus")
                    }
                }
                .accessibilityIdentifier("pushNotifications")
                if model.pushWanted {
                    switch model.pushStatus {
                    case .unreachable, .unsupported:
                        Button("Try Again") { Task { await model.enableNotifications() } }
                            .disabled(!model.session.isReady)
                            .accessibilityIdentifier("retryPushNotifications")
                    case .notAllowed:
                        Button("Open \(ThisDevice.settingsApp)") {
                            if let url = PlatformApplication.notificationSettingsURL { openURL(url) }
                        }
                        .accessibilityIdentifier("openNotificationSettings")
                    default:
                        EmptyView()
                    }
                }
                #else
                // A Mac build without push still shows the permission, which its own banners need.
                if PushService.isOffered { MacPushNotificationRows(model: model) } else { MacNotificationPermissionRow(model: model) }
                #endif
            }
            Section {
                Toggle("Message previews", isOn: Binding(get: { model.notificationPreviewsEnabled },
                    set: { enabled in Task { await model.setNotificationPreviews(enabled) } }))
                    .accessibilityIdentifier("notificationPreviews")
                Toggle("Reactions", isOn: Binding(get: { model.accountPreferences.reactionNotifications },
                    set: { on in Task { await model.updatePreferences { $0.reactionNotifications = on } } }))
                    .accessibilityIdentifier("reactionNotifications")
            }
        }
        .navigationTitle("Notifications")
        .inlineNavigationTitle()
    }
}

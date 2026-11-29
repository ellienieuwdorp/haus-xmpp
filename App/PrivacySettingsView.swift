import MessageStore
import SwiftUI
import XMPPProtocol

struct PrivacySettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        GroupedList {
            Section("Receipts") {
                Toggle("Send delivery receipts", isOn: Binding(get: { model.accountPreferences.deliveryReceipts },
                    set: { on in Task { await model.updatePreferences { $0.deliveryReceipts = on } } }))
                    .accessibilityIdentifier("deliveryReceipts")
                Toggle("Send read receipts", isOn: Binding(get: { model.accountPreferences.readReceipts },
                    set: { on in Task { await model.updatePreferences { $0.readReceipts = on } } }))
                    .accessibilityIdentifier("readReceipts")
            }
            Section("Presence") {
                Toggle("Share last seen", isOn: Binding(get: { model.accountPreferences.lastSeen },
                    set: { on in Task { await model.updatePreferences { $0.lastSeen = on } } }))
                    .accessibilityIdentifier("lastSeen")
            }
            if !model.accountID.isEmpty {
                Section {
                    NavigationLink(value: SettingsPage.blocked) {
                        LabeledContent("Blocked", value: model.blocklist.isEmpty ? "None" : "\(model.blocklist.addresses.count)")
                    }
                    .accessibilityIdentifier("blockedContacts")
                }
            }
            Section("Links and sharing") {
                // Previews off keeps every name and avatar away from the system, so suggestions read off too.
                Toggle(isOn: Binding(get: { model.shareSuggestionsEnabled && model.notificationPreviewsEnabled },
                                     set: { on in Task { await model.setShareSuggestions(on) } })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Suggest chats in Share Sheet")
                        if !model.notificationPreviewsEnabled {
                            Text("Needs message previews").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(!model.notificationPreviewsEnabled)
                .accessibilityIdentifier("shareSuggestions")
                Toggle("Link previews", isOn: Binding(get: { LinkSettings.shared.fetchPreviews }, set: { LinkSettings.shared.fetchPreviews = $0 }))
                    .accessibilityIdentifier("linkPreviews")
                #if os(iOS)
                Toggle("Open links in Safari", isOn: Binding(get: { LinkSettings.shared.openInSafari }, set: { LinkSettings.shared.openInSafari = $0 }))
                    .accessibilityIdentifier("openLinksInSafari")
                #endif
            }
        }
        .navigationTitle("Privacy")
        .inlineNavigationTitle()
    }
}

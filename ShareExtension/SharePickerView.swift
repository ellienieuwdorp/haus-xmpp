import SwiftUI

// A chat that cannot take this share is shown greyed with the reason, never hidden. The bar under the list is there from
// the start, so picking a chat moves nothing.
struct SharePickerView: View {
    @Bindable var model: ShareModel
    let next: () -> Void
    let cancel: () -> Void
    @FocusState private var searching: Bool

    private var sections: [ShareRules.Section] { ShareRules.sections(model.chats, search: model.search) }

    var body: some View {
        list
            .overlay { if model.phase == .ready, sections.isEmpty { empty } }
            .safeAreaBar(edge: .bottom) { bar }
            .navigationTitle("Send to")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel).keyboardShortcut(.cancelAction) }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $model.search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search chats")
            .searchFocused($searching)
            #endif
    }

    private var list: some View {
        List {
            ForEach(sections) { section in
                Section(title(section.kind)) {
                    ForEach(section.chats) { chat in
                        ShareChatRow(model: model, chat: chat) {
                            model.toggle(chat)
                            searching = false
                        }
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.immediately)
        #if os(macOS)
        .safeAreaBar(edge: .top) {
            TextField("Search chats", text: $model.search)
                .textFieldStyle(.roundedBorder)
                .focused($searching)
                .padding(.horizontal, 12).padding(.vertical, 8)
        }
        #endif
    }

    @ViewBuilder private var empty: some View {
        if model.search.isEmpty {
            ContentUnavailableView("No Chats Yet", systemImage: "bubble.left.and.bubble.right", description: Text("Start one in Haus XMPP."))
        } else {
            ContentUnavailableView.search(text: model.search)
        }
    }

    private func title(_ kind: ShareRules.Section.Kind) -> String {
        switch kind {
        case .recent: "Recent"
        case .contacts: "Contacts"
        case .groups: "Groups"
        }
    }

    private var bar: some View {
        ShareBar(chats: model.selectedChats, placeholder: "Choose a chat",
                 note: model.atRecipientLimit ? "You can send to \(ShareRules.maximumRecipients) chats at most." : nil) {
            Button(action: next) {
                if model.hasItems { Image(systemName: "arrow.right").font(.system(size: 18, weight: .semibold)) } else { ProgressView() }
            }
            .buttonStyle(CircularGlassButtonStyle(diameter: 44))
            .disabled(model.selection.isEmpty || !model.hasItems)
            .accessibilityLabel(model.hasItems ? "Next" : "Preparing")
            .accessibilityIdentifier("shareNext")
            .keyboardShortcut(.defaultAction)
        }
    }
}

// Who it goes to, and the button for the next step. The newest name stays in view.
struct ShareBar<Action: View>: View {
    let chats: [ShareRules.Chat]
    var placeholder = ""
    var note: String?
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(chats.isEmpty ? placeholder : ShareCopy.names(chats))
                    .foregroundStyle(chats.isEmpty ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.head)
                    .accessibilityLabel(chats.isEmpty ? placeholder : "Sending to \(ShareCopy.names(chats))")
                if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action
        }
        .padding(.horizontal, 20).padding(.vertical, 8)
    }
}

private struct ShareChatRow: View {
    let model: ShareModel
    let chat: ShareRules.Chat
    let toggle: () -> Void
    @ScaledMetric(relativeTo: .body) private var scaledAvatar: CGFloat = 36
    @Environment(\.appearance) private var appearance
    @Environment(\.dynamicTypeSize) private var typeSize
    // At accessibility sizes the name needs the width, so the avatar stops growing.
    private var avatarSize: CGFloat { min(scaledAvatar, 52) }

    private var selected: Bool { model.selection.contains(chat.id) }
    private var reason: String? { model.unavailableReason(chat) }
    private var trust: ConversationTrust { ConversationTrust(chat.encryption, isGroup: chat.isGroup, members: 0) }
    private var full: Bool { !selected && model.atRecipientLimit }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 12) {
                ChatAvatar(key: chat.id, name: chat.displayTitle, image: model.avatars[chat.id], isGroup: chat.isGroup, size: avatarSize)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chat.displayTitle).foregroundStyle(.primary).lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    if let reason {
                        Text(reason).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    } else if trust.needsReview {
                        Text(trust.subtitle).font(.footnote).foregroundStyle(trust.color)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(selected ? Color(platform: appearance.accent.tint) : Color.secondary.opacity(0.5))
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(reason != nil || full)
        .opacity(reason != nil || full ? 0.5 : 1)
        .onAppear { model.loadAvatar(chat) }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("shareChat.\(chat.id)")
        .accessibilityLabel(ShareCopy.rowLabel(chat, trust: trust, reason: reason))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint(reason == nil && full ? "You can send to \(ShareRules.maximumRecipients) chats at most." : "")
    }
}

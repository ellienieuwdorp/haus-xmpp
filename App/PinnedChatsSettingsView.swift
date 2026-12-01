import MessageStore
import SwiftUI

enum PinnedChatsPage {
    static func countLabel(_ count: Int) -> String { "\(count) of \(PinLimit.max)" }

    static func showsAddChat(count: Int) -> Bool { count < PinLimit.max }

    static func settingsValue(_ count: Int) -> String { count == 0 ? "None" : "\(count)" }

    // The chats Pin a Chat offers: the unpinned ones, newest first, narrowed by the chat list's own search match.
    static func candidates(_ chats: [ChatSummary], query: String, accountID: String) -> [ChatSummary] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let unpinned = ChatListOrder.unpinned(chats)
        return query.isEmpty ? unpinned : unpinned.filter { $0.matches(query, accountID: accountID) }
    }

    // A group whose members are not known yet shows its address, as a direct chat does.
    static func detail(for chat: ChatSummary, memberCount: Int?) -> String {
        if chat.isNoteToSelf { return NoteToSelf.subtitle }
        if let memberCount { return memberCount == 1 ? "1 member" : "\(memberCount) members" }
        return chat.id
    }
}

// A pinned or pinnable chat: avatar, name, and its address, member count or "Only you".
struct PinnedChatLabel: View {
    let model: AppModel
    let chat: ChatSummary

    var body: some View {
        let isGroup = model.isGroup(chat.id)
        HStack(spacing: 12) {
            ChatAvatar(key: chat.id, name: chat.displayTitle, image: model.avatar(for: chat.id), isGroup: isGroup,
                       isNoteToSelf: chat.isNoteToSelf, size: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(chat.displayTitle).foregroundStyle(.primary).lineLimit(1)
                Text(PinnedChatsPage.detail(for: chat, memberCount: isGroup ? model.groupChats[chat.id]?.members.count : nil))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

// Settings › Pinned Chats: the pins in dock order, always editable, with Add Chat while there is room.
struct PinnedChatsSettingsView: View {
    @Bindable var model: AppModel
    @State private var addingChat = false

    var body: some View {
        let pins = model.pinnedChats
        List {
            Section {
                ForEach(Array(pins.enumerated()), id: \.element.id) { index, chat in
                    row(chat, index: index, count: pins.count)
                }
                .onMove { source, destination in Task { await model.movePins(fromOffsets: source, toOffset: destination) } }
                if PinnedChatsPage.showsAddChat(count: pins.count) { addChat }
            } footer: {
                if pins.isEmpty { Text("Pin chats you open often to keep them one tap away.") }
            }
        }
        #if os(iOS)
        // Reorder handles show only while editing; the page has nothing else to do.
        .environment(\.editMode, .constant(.active))
        #endif
        .navigationTitle("Pinned Chats")
        .navigationSubtitle(PinnedChatsPage.countLabel(pins.count))
        .inlineNavigationTitle()
        .sheet(isPresented: $addingChat) { PinChatPicker(model: model).themedRoot() }
    }

    // The minus is the row's own button, not the list's delete: one tap unpins, with no Delete to confirm.
    private func row(_ chat: ChatSummary, index: Int, count: Int) -> some View {
        HStack(spacing: 4) {
            Button { Task { await model.unpin(chat.id) } } label: {
                EditBadge(systemName: "minus.circle.fill", color: .red)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Unpin \(chat.displayTitle)")
            .accessibilityIdentifier("unpinChat")
            PinnedChatLabel(model: model, chat: chat)
                .accessibilityElement(children: .combine)
                .accessibilityActions {
                    Button("Unpin") { Task { await model.unpin(chat.id) } }
                    if index > 0 { Button("Move Earlier") { Task { await model.movePin(chat.id, by: -1) } } }
                    if index < count - 1 { Button("Move Later") { Task { await model.movePin(chat.id, by: 1) } } }
                }
        }
    }

    private var addChat: some View {
        Button { addingChat = true } label: {
            HStack(spacing: 4) {
                EditBadge(systemName: "plus.circle.fill", color: .green)
                Text("Add Chat").foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("addPinnedChat")
    }
}

// A 22 pt badge in a 44 pt target, in the column where a list draws its own edit controls.
private struct EditBadge: View {
    let systemName: String
    let color: Color

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 22))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, color)
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)
    }
}

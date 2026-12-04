import Foundation
import MessageStore

struct ChatSummary: Identifiable {
    let id: String
    var title: String
    var preview: String
    let isPinned: Bool
    var avatarHash: String? = nil
    var lastMessageAt: Date? = nil
    var lastMessageIsOutgoing = false
    var lastMessageState: OutgoingTransportState? = nil
    var lastMessageReceipt: MessageEventKind? = nil
    var notification = ChatNotificationSetting()
    var unreadCount = 0, badgeCount = 0
    var isRequest = false
    var heldCount = 0
    var firstUnreadID: String? = nil
    var displayTitle: String { AppModel.displayName(for: id, title: title) }

    // A stranger's held messages count until the user decides: nothing can read them before.
    var newCount: Int { unreadCount == 0 && isRequest ? heldCount : unreadCount }

    // The row is about the held messages then: their time, and no older message's status.
    func holding(_ held: HeldMessages?) -> ChatSummary {
        guard let held else { return self }
        var chat = self
        chat.preview = "Encrypted message needs attention"
        chat.heldCount = held.count
        chat.lastMessageAt = [lastMessageAt, held.newestAt].compactMap(\.self).max()
        chat.lastMessageIsOutgoing = false
        return chat
    }
}

extension ChatSummary {
    @MainActor init(_ chat: StoredChat, accountID: String, isGroup: Bool, names: PeerNames) {
        let last = chat.lastMessage
        self.init(id: chat.id, title: names.name(of: chat.id) ?? chat.title,
                  preview: last.map { Self.preview($0, accountID: accountID, isGroup: isGroup) } ?? "", isPinned: chat.isPinned,
                  avatarHash: chat.avatarHash, lastMessageAt: last?.sentAt, lastMessageIsOutgoing: last?.isOutgoing ?? false,
                  lastMessageState: last?.transportState, lastMessageReceipt: chat.lastMessageReceipt, notification: chat.notification,
                  unreadCount: chat.unreadCount, badgeCount: chat.badgeCount, isRequest: chat.request != nil, firstUnreadID: chat.firstUnreadMessageID)
    }

    func named(by names: PeerNames) -> ChatSummary {
        var chat = self
        chat.title = names.name(of: id) ?? id
        return chat
    }

    @MainActor private static func preview(_ message: StoredMessage, accountID: String, isGroup: Bool) -> String {
        if message.isRetracted { return TimelineMessage.removal(isModerated: message.isModerated) }
        if let reason = message.unreadableReason { return UnreadableCopy.preview(reason) }
        return message.body.isEmpty ? message.attachment?.kindLabel ?? "" : ConversationPresenter.shownBody(of: message, accountID: accountID, isGroup: isGroup)
    }
}

import Foundation

/// A chat's unread messages: how many there are and the oldest of them. Counted and found by one statement, so the two
/// never disagree.
public struct UnreadMessages: Sendable, Equatable {
    public let count: Int
    public let firstMessageID: String
    /// What the app badge counts: in a mentions-only chat the mentions, elsewhere all of them.
    public let badgeCount: Int
    public init(count: Int, firstMessageID: String, badgeCount: Int) {
        self.count = count; self.firstMessageID = firstMessageID; self.badgeCount = badgeCount
    }
}

/// A message and how many stored messages of any kind follow it in its chat.
public struct MessagePosition: Sendable, Equatable {
    public let messageID: String
    public let newerCount: Int
}

/// Some of a chat's messages and what is unread in all of it, as of one moment.
public struct OpenChatPage: Sendable {
    public let unread: UnreadMessages?
    /// The older of the boundary asked for and the first unread message; what follows it when it was taken back.
    public let oldest: MessagePosition?
    /// `oldest` comes after the last of `messages`.
    public let oldestIsAhead: Bool
    public let messages: [StoredMessage]
    /// Whether the chat has messages before the first and after the last of `messages`.
    public let hasOlder: Bool
    public let hasNewer: Bool
    public let newestReceivedID: String?
    /// Compared with `MessageStore.chatRevision` later.
    public let revision: Int
}

extension MessageStore {
    /// One snapshot: a message another task or process stores meanwhile is in all of it or in none. `window` chooses the
    /// messages from where `oldest` and the first unread message are.
    public func openChatPage(accountID: String, chatID: String, boundary: String?,
                             window: @Sendable (_ oldest: MessagePosition?, _ firstUnread: MessagePosition?) -> ChatWindow) throws -> OpenChatPage {
        try trackChatChanges()
        try noteOtherWriters()
        return try connection.transaction(begin: "BEGIN") {
            let revision = chatRevision(accountID: accountID, chatID: chatID)
            let unread = try unreadMessages(accountID: accountID, chatID: chatID)
            let oldest = try oldestMessage(accountID: accountID, chatID: chatID, among: [boundary, unread?.firstMessageID].compactMap(\.self))
            let first = try oldest?.messageID == unread?.firstMessageID ? oldest
                : oldestMessage(accountID: accountID, chatID: chatID, among: [unread?.firstMessageID].compactMap(\.self))
            let messages = try messages(accountID: accountID, chatID: chatID, in: window(oldest, first))
            let hasOlder = try messages.first.map { try hasMessages(accountID: accountID, chatID: chatID, .older, than: $0) }
            let hasNewer = try messages.last.map { try hasMessages(accountID: accountID, chatID: chatID, .newer, than: $0) }
            var oldestIsAhead = false
            if let oldest, let last = messages.last, hasNewer == true {
                oldestIsAhead = try isNewer(accountID: accountID, messageID: oldest.messageID, than: last)
            }
            return OpenChatPage(unread: unread, oldest: oldest, oldestIsAhead: oldestIsAhead, messages: messages, hasOlder: hasOlder ?? false,
                                hasNewer: hasNewer ?? false, newestReceivedID: try newestReceived(accountID: accountID, chatID: chatID),
                                revision: revision)
        }
    }

    /// Incoming messages after each chat's read pointer and newer than its archive's history baseline, by chat; chats
    /// with none are absent. A chat never read counts every incoming message since this device joined. One index range
    /// per chat. Placeholders whose reason never `alerts` (a blocked device, a retention limit) are left out, so neither
    /// can raise the chat's count or the app badge. So are messages since unsent or removed.
    public func unreadMessages(accountID: String) throws -> [String: UnreadMessages] {
        try unreadMessages(accountID: accountID, chat: nil)
    }

    /// The same for one chat; nil when nothing in it is unread.
    public func unreadMessages(accountID: String, chatID: String) throws -> UnreadMessages? {
        try unreadMessages(accountID: accountID, chat: chatID)[chatID]
    }

    public func unreadCounts(accountID: String) throws -> [String: Int] {
        try unreadMessages(accountID: accountID).mapValues(\.count)
    }

    // Unknown IDs are ignored.
    private func oldestMessage(accountID: String, chatID: String, among messageIDs: [String]) throws -> MessagePosition? {
        guard !messageIDs.isEmpty else { return nil }
        let marks = messageIDs.map { _ in "?" }.joined(separator: ",")
        return try connection.query("""
            WITH o AS (SELECT id,sent_at FROM messages WHERE account_id=?1 AND chat_id=?2 AND id IN (\(marks)) ORDER BY sent_at,id LIMIT 1)
            SELECT m.id,(SELECT COUNT(*) FROM messages n WHERE n.account_id=?1 AND n.chat_id=?2 AND (n.sent_at,n.id) > (m.sent_at,m.id))
            FROM o JOIN messages m ON m.account_id=?1 AND m.chat_id=?2 AND (m.sent_at,m.id) >= (o.sent_at,o.id)
            WHERE (m.id=o.id OR m.outgoing=0) AND NOT \(Self.retractedCondition) ORDER BY m.sent_at,m.id LIMIT 1
            """, [.text(accountID), .text(chatID)] + messageIDs.map(Value.text))
            .first.map { MessagePosition(messageID: $0[0].string, newerCount: $0[1].integer) }
    }

    // Materialized, so each count runs once and only chats with unread messages are searched for the first.
    private func unreadMessages(accountID: String, chat: String?) throws -> [String: UnreadMessages] {
        let quiet = UnreadableReason.allCases.filter { !$0.alerts }.map { "'\($0.rawValue)'" }.joined(separator: ",")
        let unread = """
            messages m WHERE m.account_id=?1 AND m.chat_id=c.id AND m.outgoing=0 AND m.sender_id<>?1
            AND COALESCE(m.unreadable_reason,'') NOT IN (\(quiet)) AND \(Self.unreadCondition) AND NOT \(Self.retractedCondition)
            """
        let pointers = """
            LEFT JOIN chat_read_state r ON r.account_id=?1 AND r.chat_id=c.id
            LEFT JOIN read_baselines bc ON bc.account_id=?1 AND bc.archive_id=c.id
            LEFT JOIN read_baselines ba ON ba.account_id=?1 AND ba.archive_id=?1
            """
        let rows = try connection.query("""
            WITH counted AS MATERIALIZED (
                SELECT c.id,c.notification_level AS level,(SELECT COUNT(*) FROM \(unread)) AS unread FROM chats c \(pointers)
                WHERE c.account_id=?1\(chat == nil ? "" : " AND c.id=?2")
            )
            SELECT c.id,c.unread,(SELECT m.id FROM \(unread) ORDER BY m.sent_at,m.id LIMIT 1),
                CASE c.level WHEN 'mentions' THEN (SELECT COUNT(*) FROM \(unread) AND m.mentions_account=1) ELSE c.unread END
            FROM counted c \(pointers) WHERE c.unread>0
            """, [.text(accountID)] + (chat.map { [.text($0)] } ?? []))
        return Dictionary(uniqueKeysWithValues: rows.map {
            ($0[0].string, UnreadMessages(count: $0[1].integer, firstMessageID: $0[2].string, badgeCount: $0[3].integer))
        })
    }
}

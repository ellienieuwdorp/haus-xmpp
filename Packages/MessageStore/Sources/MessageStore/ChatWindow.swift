import Foundation

/// Which of a chat's messages a page holds, in timeline order: `sentAt`, then `id` for equal times.
public enum ChatWindow: Sendable, Equatable {
    /// The newest messages.
    case newest(limit: Int)
    /// The message, up to `older` before it and as many after it as `limit` leaves; the side with more fills up for the
    /// other. Reading it throws `invalidValue` when the message is not in this account's chat.
    case around(messageID: String, older: Int, limit: Int)
    /// What lies between two positions, and what is next to them.
    case span(ChatSpan)
}

/// Positions rather than messages, so a message that moved or went meanwhile does not move the page.
public struct ChatSpan: Sendable, Equatable {
    public enum End: Sendable { case oldest, newest }

    /// Inclusive.
    public var from: ChatLibraryCursor
    /// Inclusive; nil is the end of the chat.
    public var through: ChatLibraryCursor?
    /// Messages before `from` are added until there are this many.
    public var minimum: Int
    /// How many messages after `through` are added.
    public var newer: Int
    /// Of more than this many, those at the `dropping` end are left out.
    public var limit: Int
    public var dropping: End
    /// Where the chat is being read. When leaving messages out would come near it, the page is the messages around it.
    public var reader: ChatLibraryCursor?

    public init(from: ChatLibraryCursor, through: ChatLibraryCursor?, minimum: Int = 0, newer: Int = 0, limit: Int, dropping: End,
                reader: ChatLibraryCursor? = nil) {
        self.from = from; self.through = through; self.minimum = minimum; self.newer = newer; self.limit = limit; self.dropping = dropping
        self.reader = reader
    }
}

extension ChatLibraryCursor: Comparable {
    // As SQLite orders the `timeline` index: text by its bytes.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.sentAt == rhs.sentAt ? lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8) : lhs.sentAt < rhs.sentAt
    }
}

extension MessageStore {
    /// The most messages one window holds; larger limits are capped.
    public static let chatWindowLimit = 1_000
    // More messages than a screen shows.
    private static let aroundReader = 100
    // How far from the newest message `newestDisplayed` and `newestReceived` look, so their cost never follows the chat's length.
    private static let newestReach = 2_000

    // In chronological order.
    func messages(accountID: String, chatID: String, in window: ChatWindow) throws -> [StoredMessage] {
        let chat = ChatRows(accountID: accountID, chatID: chatID)
        switch window {
        case .newest(let limit):
            return try timeline(chat, .older, limit: Self.capped(limit))
        case .around(let messageID, let older, let limit):
            guard let anchor = try message(accountID: accountID, messageID: messageID), anchor.chatID == chatID else { throw MessageStoreError.invalidValue }
            return try messages(chat, around: ChatLibraryCursor(anchor), older: older, limit: Self.capped(limit))
        case .span(let span):
            let held = try messages(chat, in: span)
            guard let reader = span.reader, try cuts(held, of: span, near: reader, in: chat) else { return held }
            let limit = Self.capped(span.limit)
            return try messages(chat, around: reader, older: limit / 2, limit: limit)
        }
    }

    private func messages(_ chat: ChatRows, around position: ChatLibraryCursor, older: Int, limit: Int) throws -> [StoredMessage] {
        var after = try timeline(chat, .newer, from: position, limit: max(1, limit - older))
        let before = try timeline(chat, .older, beyond: position, limit: limit - after.count)
        let missing = limit - after.count - before.count
        if missing > 0, let last = after.last { after += try timeline(chat, .newer, beyond: ChatLibraryCursor(last), limit: missing) }
        return before + after
    }

    // Only a page at its limit left messages of the span out.
    private func cuts(_ held: [StoredMessage], of span: ChatSpan, near reader: ChatLibraryCursor, in chat: ChatRows) throws -> Bool {
        guard held.count >= Self.capped(span.limit), let first = held.first, let last = held.last else { return false }
        switch span.dropping {
        case .newest:
            guard held.suffix(Self.aroundReader).first.map({ ChatLibraryCursor($0) <= reader }) == true else { return false }
            if let through = span.through { return ChatLibraryCursor(last) < through }
            return try hasMessages(accountID: chat.accountID, chatID: chat.chatID, .newer, than: last)
        case .oldest:
            return ChatLibraryCursor(first) > span.from && held.prefix(Self.aroundReader).last.map { ChatLibraryCursor($0) >= reader } == true
        }
    }

    private func messages(_ chat: ChatRows, in span: ChatSpan) throws -> [StoredMessage] {
        let limit = Self.capped(span.limit)
        // The end that is kept is where the walk starts, so a span that grew past the limit is never read whole.
        var held = switch span.dropping {
        case .newest: try timeline(chat, .newer, from: span.from, to: span.through, limit: limit)
        case .oldest: try timeline(chat, .older, from: span.through, to: span.from, limit: limit)
        }
        if span.newer > 0, let through = span.through {
            held += try timeline(chat, .newer, beyond: through, limit: span.newer)
        }
        if held.count < span.minimum {
            held = try timeline(chat, .older, beyond: span.from, limit: span.minimum - held.count) + held
        }
        return switch span.dropping {
        case .newest: Array(held.prefix(limit))
        case .oldest: Array(held.suffix(limit))
        }
    }

    func hasMessages(accountID: String, chatID: String, _ direction: ChatDirection, than message: StoredMessage) throws -> Bool {
        let position = Self.position(ChatLibraryCursor(message))
        return try !connection.query("""
            SELECT 1 FROM messages WHERE account_id=? AND chat_id=? AND (sent_at, id) \(direction.beyond) (?, ?) LIMIT 1
            """, [.text(accountID), .text(chatID)] + position).isEmpty
    }

    func isNewer(accountID: String, messageID: String, than message: StoredMessage) throws -> Bool {
        try !connection.query("SELECT 1 FROM messages WHERE account_id=? AND id=? AND (sent_at, id) > (?, ?)",
                              [.text(accountID), .text(messageID)] + Self.position(ChatLibraryCursor(message))).isEmpty
    }

    func newestReceived(accountID: String, chatID: String) throws -> String? {
        try connection.query("""
            SELECT id FROM (SELECT id,sent_at,outgoing FROM messages WHERE account_id=? AND chat_id=?
            ORDER BY sent_at DESC, id DESC LIMIT \(Self.newestReach)) WHERE outgoing=0 ORDER BY sent_at DESC, id DESC LIMIT 1
            """, [.text(accountID), .text(chatID)]).first?[0].string
    }

    /// The newest own message a peer's displayed marker names, which covers every one before it (XEP-0333). Nil when none
    /// of the chat's newest messages has one.
    public func newestDisplayed(accountID: String, chatID: String) throws -> ChatLibraryCursor? {
        try connection.query("""
            SELECT sent_at,id FROM (SELECT id,sent_at,outgoing,wire_id FROM messages WHERE account_id=?1 AND chat_id=?2
            ORDER BY sent_at DESC, id DESC LIMIT \(Self.newestReach)) m
            WHERE outgoing=1 AND EXISTS (SELECT 1 FROM message_events e WHERE e.account_id=?1 AND e.chat_id=?2
            AND e.target_wire_id=m.wire_id AND e.kind='displayed') ORDER BY sent_at DESC, id DESC LIMIT 1
            """, [.text(accountID), .text(chatID)]).first.map {
            ChatLibraryCursor(sentAt: Date(timeIntervalSince1970: $0[0].double), id: $0[1].string)
        }
    }

    /// Whether a received message after this one has been read, so nothing is to be told about this one any more.
    public func isReadPast(accountID: String, chatID: String, messageID: String) throws -> Bool {
        try !connection.query("""
            SELECT 1 FROM chat_read_state r JOIN messages s ON s.account_id=?1 AND s.id=?3 AND s.chat_id=?2
            JOIN messages m ON m.account_id=?1 AND m.chat_id=?2 AND (m.sent_at, m.id) > (s.sent_at, s.id)
            AND (m.sent_at, m.id) <= (r.read_sent_at, r.read_message_id) AND m.outgoing=0
            WHERE r.account_id=?1 AND r.chat_id=?2 LIMIT 1
            """, [.text(accountID), .text(chatID), .text(messageID)]).isEmpty
    }

    /// False when the archive is known to have messages this device does not: history not fetched yet, or a gap.
    public func holdsWholeArchive(accountID: String, archiveID: String) throws -> Bool {
        try connection.query("""
            SELECT 1 FROM archive_backfill WHERE account_id=?1 AND archive_id=?2 AND complete=0
            UNION ALL SELECT 1 FROM archive_gaps WHERE account_id=?1 AND archive_id=?2 LIMIT 1
            """, [.text(accountID), .text(archiveID)]).isEmpty
    }

    // Walks from `start` (nil: that end of the chat) to `stop`, both inclusive.
    private func timeline(_ chat: ChatRows, _ direction: ChatDirection, from start: ChatLibraryCursor? = nil,
                          to stop: ChatLibraryCursor? = nil, limit: Int) throws -> [StoredMessage] {
        try timeline(chat, direction, [start.map { (direction.beyond + "=", $0) }, stop.map { (direction.opposite.beyond + "=", $0) }], limit: limit)
    }

    private func timeline(_ chat: ChatRows, _ direction: ChatDirection, beyond start: ChatLibraryCursor, limit: Int) throws -> [StoredMessage] {
        try timeline(chat, direction, [(direction.beyond, start)], limit: limit)
    }

    private func timeline(_ chat: ChatRows, _ direction: ChatDirection, _ bounds: [(String, ChatLibraryCursor)?], limit: Int) throws -> [StoredMessage] {
        let bounds = bounds.compactMap(\.self)
        // Row values, so SQLite seeks to a bound in the `timeline` index.
        let sql = Self.selectMessages + " WHERE messages.account_id=? AND chat_id=?" + bounds.map { " AND (sent_at, id) \($0.0) (?, ?)" }.joined()
            + (direction == .older ? " ORDER BY sent_at DESC, id DESC" : " ORDER BY sent_at, id") + " LIMIT ?"
        let values = [.text(chat.accountID), .text(chat.chatID)] + bounds.flatMap { Self.position($0.1) } + [Value.integer(max(0, limit))]
        let rows = try connection.query(sql, values).map(Self.decodeRow)
        return direction == .older ? rows.reversed() : rows
    }

    private static func capped(_ limit: Int) -> Int { max(0, min(limit, chatWindowLimit)) }
}

enum ChatDirection {
    case older, newer

    var beyond: String { self == .older ? "<" : ">" }
    var opposite: Self { self == .older ? .newer : .older }
}

private struct ChatRows {
    let accountID: String
    let chatID: String
}

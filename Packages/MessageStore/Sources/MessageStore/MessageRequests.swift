import Foundation

/// What the user decided about a chat someone else started. A chat the user started or wrote in has none.
public enum MessageRequest: Sendable, Equatable {
    case pending
    /// Out of the chat list until the sender writes again.
    case declined
}

extension MessageRequest {
    // `chats.request` is NULL for a chat the user takes part in, 0 for a pending request, else the newest message the user declined.
    static func migrate(_ connection: Connection) throws {
        guard try connection.query("SELECT 1 FROM pragma_table_info('chats') WHERE name='request'").isEmpty else { return }
        try connection.execute("ALTER TABLE chats ADD COLUMN request REAL")
        // A room's messages come from its members, never from the room's own address.
        try connection.execute("""
            UPDATE chats SET request=0 WHERE id<>account_id
            AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.account_id=chats.account_id AND m.chat_id=chats.id
                            AND (m.outgoing=1 OR m.sender_id<>chats.id))
            AND (EXISTS (SELECT 1 FROM messages m WHERE m.account_id=chats.account_id AND m.chat_id=chats.id)
                 OR EXISTS (SELECT 1 FROM pending_encrypted_inbox p WHERE p.account_id=chats.account_id AND p.sender=chats.id))
            """)
    }
}

extension MessageStore {
    /// Those of a message request wait until the user accepts it.
    public func queuedReceipts(accountID: String) throws -> [StoredUpdate] {
        try connection.query("""
            SELECT \(Self.updateColumns) FROM outgoing_updates WHERE account_id=?1 AND kind IN ('receipt','marker') AND state='queued'
            AND chat_id NOT IN (SELECT id FROM chats WHERE account_id=?1 AND request IS NOT NULL) ORDER BY sequence LIMIT 1000
            """, [.text(accountID)]).map(Self.decodeUpdate)
    }

    public func messageRequests(accountID: String) throws -> [String: MessageRequest] {
        let rows = try connection.query("SELECT id,request FROM chats WHERE account_id=? AND request IS NOT NULL", [.text(accountID)])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0[0].string, $0[1].double == 0 ? .pending : .declined) })
    }

    /// Ends the request without telling the sender; what it still owed a notification goes with it. A message newer than
    /// those the user declined opens it again; `date` stands in when none has a time.
    public func declineRequest(accountID: String, chatID: String, at date: Date) throws {
        let values: [Value] = [.text(accountID), .text(chatID)]
        try connection.transaction {
            try connection.execute("""
                UPDATE chats SET request=COALESCE((SELECT MAX(sent_at) FROM (
                    SELECT sent_at FROM messages WHERE account_id=?1 AND chat_id=?2
                    UNION ALL SELECT sent_at FROM pending_notification_candidates WHERE account_id=?1 AND chat_id=?2)), ?3)
                WHERE account_id=?1 AND id=?2 AND request=0
                """, values + [.real(date.timeIntervalSince1970)])
            guard try connection.query("SELECT changes()").first?[0].integer == 1 else { return }
            try connection.execute("""
                DELETE FROM notification_candidates WHERE account_id=?1
                AND message_id IN (SELECT id FROM messages WHERE account_id=?1 AND chat_id=?2)
                """, values)
            try connection.execute("DELETE FROM pending_notification_candidates WHERE account_id=?1 AND chat_id=?2", values)
        }
    }

    /// False for a message request, declined ones included, and for someone without a chat.
    public func takesPart(accountID: String, chatID: String) throws -> Bool {
        try !connection.query("SELECT 1 FROM chats WHERE account_id=? AND id=? AND request IS NULL", [.text(accountID), .text(chatID)]).isEmpty
    }

    /// Whether the other side of a direct chat can tell that this device is online: it gets delivery receipts, or a
    /// message the user wrote here after `date` was sent.
    public func answersChat(accountID: String, chatID: String, since date: Date) throws -> Bool {
        let receipts = try accountPreferences(accountID: accountID).deliveryReceipts
        return try !connection.query("""
            SELECT 1 FROM chats c WHERE account_id=?1 AND id=?2 AND request IS NULL
            AND (?3 OR EXISTS (SELECT 1 FROM messages m JOIN outbox o ON o.account_id=m.account_id AND o.message_id=m.id
                               WHERE m.account_id=?1 AND m.chat_id=?2 AND m.sent_at>?4 AND o.state NOT IN ('queued','failed')))
            """, [.text(accountID), .text(chatID), .integer(receipts ? 1 : 0), .real(date.timeIntervalSince1970)]).isEmpty
    }

    /// The user takes part in these chats from now on. Needs no transport lease.
    public func acceptRequests(accountID: String, chatIDs: [String]) throws {
        try connection.transaction { for chatID in chatIDs { try acceptRequest(accountID: accountID, chatID: chatID) } }
    }

    func acceptRequest(accountID: String, chatID: String) throws {
        try connection.execute("UPDATE chats SET request=NULL WHERE account_id=? AND id=? AND request IS NOT NULL", [.text(accountID), .text(chatID)])
    }

    /// Adds the chat a received or copied message belongs to. What someone else sends to a new direct chat, or to one
    /// declined before, is a message request; our own message, from any device, takes the chat up.
    public func openChat(accountID: String, chatID: String, senderID: String, isOutgoing: Bool, sentAt: Date) throws {
        let isRequest = !isOutgoing && senderID == chatID && senderID != accountID
        try connection.execute("""
            INSERT INTO chats(account_id,id,title,request) VALUES(?1,?2,?2,?3)
            ON CONFLICT(account_id,id) DO UPDATE SET request=0 WHERE request>0 AND request<?4 AND excluded.request IS NOT NULL
            """, [.text(accountID), .text(chatID), isRequest ? .real(0) : .null, .real(sentAt.timeIntervalSince1970)])
        if isOutgoing { try acceptRequest(accountID: accountID, chatID: chatID) }
    }
}

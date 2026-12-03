import Foundation

// An own message from another client answers what is older and was stored before it (`rowid`): what comes later still alerts.
extension MessageStore {
    func updateNotifications(for message: StoredMessage, groupMembers: [String], correctsEarlierMessage: Bool) throws {
        if message.isOutgoing { return try dismissNotifications(answeredBy: message) }
        // A room correction is stored as its own row, but edits a message the user was already alerted about.
        guard !correctsEarlierMessage,
              try queuesNotification(accountID: message.accountID, message: message, groupMembers: groupMembers) else { return }
        try connection.execute("INSERT INTO notification_candidates(account_id,message_id) VALUES(?,?)",
                               [.text(message.accountID), .text(message.id)])
    }

    private func dismissNotifications(answeredBy reply: StoredMessage) throws {
        let chat: [Value] = [.text(reply.accountID), .text(reply.chatID)]
        let values = chat + [.real(reply.sentAt.timeIntervalSince1970)]
        // `CROSS JOIN` starts from the few candidates instead of the chat's history.
        try connection.execute("""
            DELETE FROM notification_candidates WHERE account_id=?1 AND message_id IN (
                SELECT n.message_id FROM notification_candidates n
                CROSS JOIN messages m ON m.account_id=n.account_id AND m.id=n.message_id
                WHERE n.account_id=?1 AND m.chat_id=?2 AND m.sent_at<?3)
            """, values)
        try connection.execute("DELETE FROM pending_notification_candidates WHERE account_id=?1 AND chat_id=?2 AND sent_at<?3", values)
        try connection.execute("DELETE FROM reaction_notification_candidates WHERE account_id=?1 AND chat_id=?2 AND reacted_at<?3", values)
        let posted = try connection.query("""
            SELECT actor_id,target_message_id FROM reaction_notifications_posted WHERE account_id=? AND chat_id=?
            """, chat)
        for row in posted {
            let latest = try reactions(accountID: reply.accountID, chatID: reply.chatID, messageID: row[1].string)
                .first { $0.actorID == row[0].string }
            guard let latest, latest.updatedAt < reply.sentAt else { continue }
            try connection.execute("""
                DELETE FROM reaction_notifications_posted WHERE account_id=? AND chat_id=? AND actor_id=? AND target_message_id=?
                """, chat + row)
        }
    }

    /// Changes when ciphertext from another device of the account is stored, whichever process stored it.
    public func newestFromOwnDevices(accountID: String) throws -> Int {
        try connection.query("SELECT COALESCE(MAX(rowid),0) FROM encrypted_inbox WHERE account_id=?1 AND sender=?1",
                             [.text(accountID)]).first?[0].integer ?? 0
    }

    /// Which of `messageIDs` the user answered from another client, whose messages have no outbox row here.
    public func answeredNotificationMessageIDs(accountID: String, messageIDs: Set<String>) throws -> Set<String> {
        guard !messageIDs.isEmpty else { return [] }
        guard messageIDs.count <= 1000 else { throw MessageStoreError.invalidValue }
        let ids = messageIDs.sorted()
        return Set(try connection.query("""
            SELECT m.id FROM messages m WHERE m.account_id=? AND m.id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
            AND EXISTS (SELECT 1 FROM messages o WHERE o.account_id=m.account_id AND o.chat_id=m.chat_id AND o.sent_at>m.sent_at
                AND o.rowid>m.rowid AND o.outgoing=1 AND o.unreadable_reason IS NULL AND o.encryption_profile IS NOT NULL
                AND NOT EXISTS (SELECT 1 FROM outbox s WHERE s.account_id=o.account_id AND s.message_id=o.id))
            """, [.text(accountID)] + ids.map(Value.text)).map { $0[0].string })
    }
}

import Foundation

/// Where a received message's `sentAt` comes from. Nil for what this device sent and for rows older than the column.
public enum MessageTimeSource: String, Sendable, Codable {
    /// When it arrived here, or our own server's stamp on a stanza it held for this device.
    case delivery
    case archive

    static func migrate(_ connection: Connection) throws {
        guard try connection.query("SELECT 1 FROM pragma_table_info('messages') WHERE name='time_source'").isEmpty else { return }
        try connection.execute("ALTER TABLE messages ADD COLUMN time_source TEXT")
    }
}

extension MessageStore {
    // Our own sends keep this device's clock, which differs from the server's by some seconds, as does the delivery:
    // correcting so little would only put answers before their questions.
    static let deliveryTolerance: TimeInterval = 60

    /// The archive's copy of a message already stored corrects a delivery time, once. The read pointer stays, and so does
    /// a time whose correction would make a read message unread or an unread one read. `stanzaID` is the copy's archive
    /// ID: a replay of the same ciphertext has another. Never alerts.
    public func correctTime(accountID: String, sender: String, digest: String, stanzaID: String, archivedAt: Date) throws {
        let time = archivedAt.timeIntervalSince1970
        guard time.isFinite else { throw MessageStoreError.invalidValue }
        guard let found = try connection.query("""
            SELECT m.id,m.sent_at FROM encrypted_inbox i JOIN messages m ON m.account_id=i.account_id AND m.id=i.message_id
            LEFT JOIN group_message_references g ON g.account_id=m.account_id AND g.message_id=m.id
            WHERE i.account_id=?1 AND i.sender=?2 AND i.digest=?3 AND m.time_source='delivery'
            AND COALESCE(m.stanza_id,g.stanza_id)=?4 AND ABS(m.sent_at-?5)>?6
            """, [.text(accountID), .text(sender), .text(digest), .text(stanzaID), .real(time), .real(Self.deliveryTolerance)]).first else { return }
        let key: [Value] = [.text(accountID), found[0]]
        func isUnread() throws -> Bool {
            try !connection.query("SELECT 1 FROM messages m \(Self.readJoins) WHERE m.account_id=? AND m.id=? AND \(Self.unreadCondition)", key).isEmpty
        }
        try connection.transaction {
            let wasUnread = try isUnread()
            try connection.execute("UPDATE messages SET sent_at=?3,time_source='archive' WHERE account_id=?1 AND id=?2", key + [.real(time)])
            guard try isUnread() != wasUnread else { return }
            try connection.execute("UPDATE messages SET sent_at=?3,time_source='delivery' WHERE account_id=?1 AND id=?2", key + [found[1]])
        }
    }
}

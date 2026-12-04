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
    private static let justAfter: TimeInterval = 0.001

    /// The archive's copy of a stored message corrects a delivery time, once, but never past the edge of what is read.
    /// `stanzaID` is the copy's archive ID: a replay of the same ciphertext has another.
    public func correctTime(accountID: String, sender: String, digest: String, stanzaID: String, archivedAt: Date) throws {
        var time = archivedAt.timeIntervalSince1970
        guard time.isFinite else { throw MessageStoreError.invalidValue }
        // Until an archive's first page is committed nothing separates its history from what is new.
        guard let found = try connection.query("""
            SELECT m.id,m.outgoing,\(Self.unreadCondition),MAX(COALESCE(r.read_sent_at,-1e308),COALESCE(bc.sent_at,ba.sent_at,-1e308))
            FROM encrypted_inbox i JOIN messages m ON m.account_id=i.account_id AND m.id=i.message_id
            LEFT JOIN group_message_references g ON g.account_id=m.account_id AND g.message_id=m.id \(Self.readJoins)
            WHERE i.account_id=?1 AND i.sender=?2 AND i.digest=?3 AND m.time_source='delivery'
            AND COALESCE(m.stanza_id,g.stanza_id)=?4 AND ABS(m.sent_at-?5)>?6
            AND CASE WHEN g.message_id IS NULL THEN m.account_id ELSE m.chat_id END IN (
                SELECT archive_id FROM archive_checkpoints WHERE account_id=?1 UNION SELECT archive_id FROM read_baselines WHERE account_id=?1)
            """, [.text(accountID), .text(sender), .text(digest), .text(stanzaID), .real(time), .real(Self.deliveryTolerance)]).first else { return }
        if found[1].integer == 0 {
            let readThrough = found[3].double
            time = found[2].integer == 1 ? max(time, readThrough + Self.justAfter) : min(time, readThrough - Self.justAfter)
        }
        try connection.execute("UPDATE messages SET sent_at=?3,time_source='archive' WHERE account_id=?1 AND id=?2",
                               [.text(accountID), found[0], .real(time)])
    }

    // The stream delivers reactions in order, but times come from two clocks and may be whole seconds: an earlier reaction
    // must not outlast a later one. Our own may really be newer, made here while offline.
    func followingNewest(_ event: MessageEvent, accountID: String) throws -> MessageEvent {
        let time = event.updatedAt.timeIntervalSince1970
        let newest = try connection.query("""
            SELECT updated_at FROM message_events WHERE account_id=?1 AND chat_id=?2 AND actor_id=?3 AND target_wire_id=?4 AND kind=?5
            AND updated_at>=?6 AND (actor_id<>account_id OR updated_at<?6+?7) ORDER BY updated_at DESC LIMIT 1
            """, [.text(accountID), .text(event.chatID), .text(event.actorID), .text(event.targetWireID), .text(event.kind.rawValue),
                  .real(time), .real(Self.deliveryTolerance)]).first?[0].double
        guard let newest else { return event }
        return MessageEvent(id: event.id, chatID: event.chatID, actorID: event.actorID, targetWireID: event.targetWireID, kind: event.kind,
                            payload: event.payload, updatedAt: Date(timeIntervalSince1970: newest + Self.justAfter))
    }
}

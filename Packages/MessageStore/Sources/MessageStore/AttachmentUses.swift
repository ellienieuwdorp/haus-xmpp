import Foundation

/// A message's file as the file cache knows it.
public struct AttachmentUse: Sendable, Equatable {
    public let messageID: String
    public let attachment: StoredAttachment
    public let isUnsent: Bool
}

extension MessageStore {
    /// Every file the account's messages share. Unsent messages keep their row, so the files only they used are known.
    public func attachmentUses(accountID: String) throws -> [AttachmentUse] {
        let unsent = try unsentFiles(accountID: accountID)
        let rows = try connection.query("SELECT message_id,name,media_type,size,hash,url,upload_state FROM attachments WHERE account_id=?", [.text(accountID)])
        return rows.map { row in
            let attachment = StoredAttachment(name: row[1].string, mediaType: row[2].string, size: row[3].integer, hash: row[4].string, secret: Data(),
                                              url: row[5].optionalString, uploadState: row[6].optionalString.flatMap { .init(rawValue: $0) })
            return AttachmentUse(messageID: row[0].string, attachment: attachment, isUnsent: unsent.contains(row[0].string))
        }
    }

    /// Whether any process recorded a retraction since the call that returned `cursor`; 0 looks at everything.
    public func newRetractions(accountID: String, after cursor: Int) throws -> (found: Bool, cursor: Int) {
        let row = try connection.query("SELECT MAX(account_id=? AND kind='retraction'),MAX(rowid) FROM message_events WHERE rowid>?",
                                       [.text(accountID), .integer(cursor)])[0]
        return (row[0].integer == 1, max(cursor, row[1].integer))
    }

    // A retraction only counts once the timeline's own rules accept it.
    private func unsentFiles(accountID: String) throws -> Set<String> {
        // CROSS JOIN keeps the planner from starting at every message.
        let candidates = try connection.query("""
            SELECT m.chat_id,m.id FROM attachments a CROSS JOIN messages m ON m.account_id=a.account_id AND m.id=a.message_id
            WHERE a.account_id=? AND EXISTS (SELECT 1 FROM message_events e WHERE e.account_id=m.account_id AND e.chat_id=m.chat_id AND e.kind='retraction'
            AND e.target_wire_id IN (m.wire_id,(SELECT r.stanza_id FROM group_message_references r WHERE r.account_id=m.account_id AND r.message_id=m.id)))
            """, [.text(accountID)])
        var unsent: Set<String> = []
        for (chat, rows) in Dictionary(grouping: candidates, by: { $0[0].string }) {
            let ids = rows.map { $0[1].string }
            for start in stride(from: 0, to: ids.count, by: 1000) {
                let events = try eventsForChat(accountID: accountID, chatID: chat, messageIDs: Set(ids[start ..< min(start + 1000, ids.count)]))
                for (id, events) in events where try message(accountID: accountID, messageID: id)?.applying(events).isRetracted == true { unsent.insert(id) }
            }
        }
        return unsent
    }
}

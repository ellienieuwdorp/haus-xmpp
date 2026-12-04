import Foundation

/// A conversation's retained ciphertext: what arrived and is not decrypted yet.
public struct HeldMessages: Sendable, Equatable {
    /// Those that would show as a message; a held reaction or receipt is none.
    public internal(set) var count = 0
    public internal(set) var newestAt: Date?

    public init(count: Int = 0, newestAt: Date? = nil) { self.count = count; self.newestAt = newestAt }
}

extension MessageStore {
    /// By conversation, from the metadata kept beside the ciphertext.
    public func heldMessages(accountID: String) throws -> [String: HeldMessages] {
        let rows = try connection.query("""
            WITH held AS MATERIALIZED (
                SELECT rowid AS position,sender,CAST(wire AS TEXT) AS wire FROM pending_encrypted_inbox
                WHERE account_id=?1 AND json_valid(CAST(wire AS TEXT))
            )
            SELECT sender,json_extract(wire,'$.message.room'),json_extract(wire,'$.to'),json_extract(wire,'$.sentAt'),
                COALESCE(json_extract(wire,'$.expectsBubble'),json_extract(wire,'$.message.hasFallbackBody'),1)
            FROM held ORDER BY position
            """, [.text(accountID)])
        var held: [String: HeldMessages] = [:]
        for row in rows {
            let sender = row[0].string
            guard let chat = row[1].optionalString ?? (sender == accountID ? row[2].optionalString.map { String($0.prefix { $0 != "/" }) } : sender),
                  case .integer(1) = row[4] else { continue }
            let sentAt = row[3].double == 0 ? nil : Date(timeIntervalSinceReferenceDate: row[3].double)
            let newestAt = [held[chat]?.newestAt, sentAt].compactMap(\.self).max()
            held[chat] = HeldMessages(count: (held[chat]?.count ?? 0) + 1, newestAt: newestAt)
        }
        return held
    }
}

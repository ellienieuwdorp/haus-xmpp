import Foundation

extension MessageStore {
    /// One bounded query for a displayed timeline: every kind, latest per actor. Ambiguity is
    /// checked against the entire conversation, including colliding message IDs outside the page.
    public func eventsForChat(accountID: String, chatID: String,
                              messageIDs: Set<String>) throws -> [String: [MessageEvent]] {
        guard messageIDs.count <= 1000 else { throw MessageStoreError.invalidValue }
        guard !messageIDs.isEmpty else { return [:] }
        let ids = messageIDs.sorted()
        let rows = try connection.query(Self.chatEventsSQL(messages: ids.count), [.text(accountID), .text(chatID)] + ids.map(Value.text))
        var result: [String: [MessageEvent]] = [:]
        for row in rows { result[row[0].string, default: []].append(try Self.decodeEvent(Array(row.dropFirst()))) }
        return result
    }

    // ?1 is the account, ?2 the chat, the rest message IDs. Every part seeks an index by message or wire ID (a unary `+`
    // keeps the planner off the chat-wide ones), so the cost follows the messages asked for and not the chat's length.
    static func chatEventsSQL(messages count: Int) -> String {
        let placeholders = (0..<count).map { "?\($0 + 3)" }.joined(separator: ",")
        return """
            WITH requested AS (
                SELECT id,wire_id,wire_id_authenticated AS authenticated FROM messages
                WHERE account_id=?1 AND +chat_id=?2 AND +wire_id IS NOT NULL AND id IN (\(placeholders))
                UNION ALL
                SELECT r.message_id,r.stanza_id,0 FROM group_message_references r JOIN messages m
                ON m.account_id=r.account_id AND m.id=r.message_id AND m.chat_id=r.room AND m.encryption_profile='modern'
                WHERE r.account_id=?1 AND +r.room=?2 AND r.message_id IN (\(placeholders))
            ), unique_targets AS (
                -- Same rule as reactionTarget: authenticated wins, unauthenticated must be alone.
                SELECT r.id,r.wire_id FROM requested r WHERE (
                    SELECT COUNT(*) FROM messages m WHERE m.account_id=?1 AND m.chat_id=?2
                    AND m.wire_id=r.wire_id AND m.wire_id_authenticated>=r.authenticated
                )+(
                    SELECT COUNT(*) FROM group_message_references g JOIN messages m
                    ON m.account_id=g.account_id AND m.id=g.message_id AND m.chat_id=g.room AND m.encryption_profile='modern'
                    WHERE g.account_id=?1 AND g.room=?2 AND g.stanza_id=r.wire_id AND r.authenticated=0
                )=1
            ), latest AS (
                SELECT t.id AS message_id,e.id,e.chat_id,e.actor_id,e.target_wire_id,e.kind,e.payload_json,e.updated_at,
                ROW_NUMBER() OVER (PARTITION BY t.id,e.actor_id,e.kind ORDER BY e.updated_at DESC,e.id DESC) AS position
                FROM unique_targets t JOIN message_events e
                ON e.account_id=?1 AND e.chat_id=?2 AND e.target_wire_id=t.wire_id
                JOIN messages m ON m.account_id=e.account_id AND m.chat_id=e.chat_id AND m.id=t.id
                -- Only the sender may unsend or rewrite a message.
                WHERE e.kind NOT IN ('retraction','correction') OR e.actor_id=m.sender_id
            )
            SELECT message_id,id,chat_id,actor_id,target_wire_id,kind,payload_json,updated_at
            FROM latest WHERE position=1 ORDER BY message_id,actor_id,kind
            """
    }
}

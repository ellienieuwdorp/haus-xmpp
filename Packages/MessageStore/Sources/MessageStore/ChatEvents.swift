import Foundation
import XMPPProtocol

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

    /// The originals of replies that quote no words, by the reference each reply names.
    public func originals(ofWordlessReplies messages: [StoredMessage]) throws -> [String: StoredMessage] {
        var result: [String: StoredMessage] = [:]
        for message in messages {
            guard let reply = message.reply, reply.body.isEmpty, let reference = reply.wireID, result[reference] == nil,
                  let original = try reactionTarget(accountID: message.accountID, chatID: message.chatID, wireID: reference) else { continue }
            result[reference] = original.applying(try events(accountID: message.accountID, chatID: message.chatID, messageID: original.id))
        }
        return result
    }

    /// Each actor's latest event per kind for one message, sorted by actor.
    public func events(accountID: String, chatID: String, messageID: String) throws -> [MessageEvent] {
        try eventsForChat(accountID: accountID, chatID: chatID, messageIDs: [messageID])[messageID] ?? []
    }

    // XEP-0308 lets a correction name the previous correction instead of the original. Whichever arrives first, each
    // event ends up naming the original.
    func targetingOriginal(_ event: MessageEvent, accountID: String) throws -> MessageEvent {
        guard event.kind == .retraction || event.kind == .correction else { return event }
        if event.kind == .correction, event.actorID == accountID, event.namesRoomMessage {
            try nameOwnRoomMessage(accountID: accountID, chatID: event.chatID, messageID: event.targetID)
        }
        guard try reactionTarget(accountID: accountID, chatID: event.chatID, wireID: event.targetWireID) == nil,
              let original = try connection.query("""
                SELECT target_wire_id FROM message_events WHERE account_id=? AND chat_id=? AND actor_id=? AND id=? AND kind='correction'
                """, [.text(accountID), .text(event.chatID), .text(event.actorID), .text(event.targetID)]).first?[0].string else { return event }
        return MessageEvent(id: event.id, chatID: event.chatID, actorID: event.actorID, targetWireID: original, kind: event.kind,
                            payload: event.payload, updatedAt: event.updatedAt)
    }

    // A message sent from this device gets its reference when an edit first names it.
    private func nameOwnRoomMessage(accountID: String, chatID: String, messageID: String) throws {
        guard let reference = MessageEvent.roomReference(sender: accountID, id: messageID) else { return }
        try connection.execute("""
            UPDATE messages SET wire_id=?1 WHERE account_id=?2 AND id=?3 AND chat_id=?4 AND sender_id=?2 AND outgoing=1
            AND encryption_profile='modern' AND wire_id IS NULL AND EXISTS (SELECT 1 FROM outbox o WHERE o.account_id=?2 AND o.message_id=?3)
            """, [.text(reference), .text(accountID), .text(messageID), .text(chatID)])
    }

    // What our retraction or correction of `target` names it by; nil when no one else could tell which message is meant.
    func updateReference(to target: StoredMessage, kind: MessageEventKind) throws -> String? {
        let assigned = try reactionReference(accountID: target.accountID, messageID: target.id)
        guard kind == .correction, !target.wireIDAuthenticated, assigned != nil else { return assigned ?? target.wireID }
        try nameOwnRoomMessage(accountID: target.accountID, chatID: target.chatID, messageID: target.id)
        return try message(accountID: target.accountID, messageID: target.id)?.wireID
    }

    func retargetEvents(naming correction: MessageEvent, accountID: String) throws {
        guard let name = correction.namesRoomMessage ? MessageEvent.roomReference(sender: correction.actorID, id: correction.id) : correction.id,
              try reactionTarget(accountID: accountID, chatID: correction.chatID, wireID: name) == nil else { return }
        try connection.execute("""
            UPDATE message_events SET target_wire_id=? WHERE account_id=? AND chat_id=? AND target_wire_id=? AND actor_id=?
            AND kind IN ('retraction','correction')
            """, [.text(correction.targetWireID), .text(accountID), .text(correction.chatID), .text(name), .text(correction.actorID)])
    }

    /// Drops the ciphertext of an update that is queued and so was never written; false for any other. Its event ID stays,
    /// so the update could not apply twice.
    public func discardUnsentUpdateWire(accountID: String, updateID: String) throws -> Bool {
        try connection.execute("UPDATE outgoing_updates SET wire=NULL WHERE account_id=? AND id=? AND state='queued'",
                               [.text(accountID), .text(updateID)])
        return try connection.query("SELECT changes()").first?[0].integer == 1
    }

    func forgetRetracted(by event: MessageEvent, accountID: String) throws {
        guard let target = try reactionTarget(accountID: accountID, chatID: event.chatID, wireID: event.targetWireID),
              target.senderID == event.actorID || event.isModeration else { return }
        // An unsent message no longer deserves an alert; a corrected one alerts with its new text through the projection.
        try connection.execute("DELETE FROM notification_candidates WHERE account_id=? AND message_id=?",
                               [.text(accountID), .text(target.id)])
        try connection.execute("DELETE FROM reaction_notification_candidates WHERE account_id=? AND target_message_id=?",
                               [.text(accountID), .text(target.id)])
        try connection.execute("DELETE FROM reaction_notifications_posted WHERE account_id=? AND target_message_id=?",
                               [.text(accountID), .text(target.id)])
        // An unsent message keeps no preview: the sender took the link back. A server may still return our own unsend.
        guard event.actorID != accountID else { return }
        try connection.execute("DELETE FROM message_link_previews WHERE account_id=? AND message_id=?",
                               [.text(accountID), .text(target.id)])
    }

    // Same rule as reactionTarget: authenticated wins, unauthenticated must be alone.
    private static func namesOneMessage(account: String, chat: String, wireID: String, authenticated: String) -> String {
        """
        ((SELECT COUNT(*) FROM messages t WHERE t.account_id=\(account) AND t.chat_id=\(chat)
            AND t.wire_id=\(wireID) AND t.wire_id_authenticated>=\(authenticated)
        )+(SELECT COUNT(*) FROM group_message_references g JOIN messages t
            ON t.account_id=g.account_id AND t.id=g.message_id AND t.chat_id=g.room AND t.encryption_profile='modern'
            WHERE g.account_id=\(account) AND g.room=\(chat) AND g.stanza_id=\(wireID) AND \(authenticated)=0
        )=1)
        """
    }

    // Whether its sender unsent message `m` or its room removed it, by the rules of `chatEventsSQL`.
    static let retractedCondition = """
        EXISTS (SELECT 1 FROM message_events e WHERE e.account_id=m.account_id AND e.chat_id=m.chat_id AND e.kind='retraction'
            AND e.target_wire_id IN (m.wire_id,(SELECT s.stanza_id FROM group_message_references s WHERE s.account_id=m.account_id AND s.message_id=m.id))
            AND (e.actor_id=m.sender_id OR e.payload_json='\(MessageEvent.moderation)')
            AND \(namesOneMessage(account: "m.account_id", chat: "m.chat_id", wireID: "e.target_wire_id",
                                   authenticated: "(CASE WHEN e.target_wire_id=m.wire_id THEN m.wire_id_authenticated ELSE 0 END)")))
        """

    /// Changes when a message of the account is unsent or removed, whichever process stored it.
    public func newestRetraction(accountID: String) throws -> Int {
        try connection.query("SELECT COALESCE(MAX(rowid),0) FROM message_events WHERE account_id=? AND kind='retraction'",
                             [.text(accountID)]).first?[0].integer ?? 0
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
                SELECT r.id,r.wire_id FROM requested r
                WHERE \(namesOneMessage(account: "?1", chat: "?2", wireID: "r.wire_id", authenticated: "r.authenticated"))
            ), latest AS (
                SELECT t.id AS message_id,e.id,e.chat_id,e.actor_id,e.target_wire_id,e.kind,e.payload_json,e.updated_at,
                ROW_NUMBER() OVER (PARTITION BY t.id,e.actor_id,e.kind ORDER BY e.updated_at DESC,e.id DESC) AS position
                FROM unique_targets t JOIN message_events e
                ON e.account_id=?1 AND e.chat_id=?2 AND e.target_wire_id=t.wire_id
                JOIN messages m ON m.account_id=e.account_id AND m.chat_id=e.chat_id AND m.id=t.id
                -- Only the sender may unsend or rewrite a message, and only the room may remove it.
                WHERE e.kind NOT IN ('retraction','correction') OR e.actor_id=m.sender_id OR e.payload_json='\(MessageEvent.moderation)'
            )
            SELECT message_id,id,chat_id,actor_id,target_wire_id,kind,payload_json,updated_at
            FROM latest WHERE position=1 ORDER BY message_id,actor_id,kind
            """
    }
}

extension MessageEvent {
    /// What a room correction targets. XEP-0308 names the ID the sender gave the message, so it counts only among that
    /// sender's own messages. No ID on the wire holds a space, so none can be mistaken for a reference.
    public static func roomReference(sender: String, id: String) -> String? {
        let reference = sender + " " + id
        guard MessageContent.validAddress(sender), MessageContent.validIdentifier(id), reference.utf8.count <= 1_024 else { return nil }
        return reference
    }

    /// The target's ID on the wire.
    public var targetID: String { Self.wireID(of: targetWireID) }
    public static func wireID(of reference: String) -> String { reference.split(separator: " ").last.map(String.init) ?? reference }

    /// The payload of a room's own retraction. `validateEvent` takes it from no one else.
    public static let moderation = #"{"moderated":true}"#
    public var isModeration: Bool { kind == .retraction && payload == Self.moderation }

    var namesRoomMessage: Bool { targetWireID.contains(" ") }
}

extension StoredMessage {
    /// Links the reply to its original among `originals`, by the ID the reply names, and quotes the author and words from there.
    /// `wordless` holds originals for replies without words only: in a direct chat a quote keeps the words it was sent with.
    public func quoting(from originals: [String: StoredMessage], wordless: [String: StoredMessage] = [:]) -> StoredMessage {
        guard let reply, let wireID = reply.wireID,
              let original = originals[wireID] ?? (reply.body.isEmpty ? wordless[wireID] : nil) else { return self }
        var result = self
        result.reply = MessageReply(messageID: original.id, senderID: original.senderID,
                                    body: original.isRetracted ? reply.body : original.quoteText, wireID: wireID, mediaType: original.attachment?.mediaType)
        return result
    }
}

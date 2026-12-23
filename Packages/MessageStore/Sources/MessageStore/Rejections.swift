import Foundation

/// What `MessageStore.rejectOutgoing` failed: a message row, or an update (reaction, receipt, retraction, correction,
/// key transport), which has no bubble of its own.
public struct RejectedOutgoing: Sendable, Equatable {
    public let chatID: String
    /// The failed message; nil when the bounce named an update.
    public let messageID: String?
    public let rejection: String
    /// The edit or unsend its message now shows as failed.
    public let revision: ReturnedRevision?
    /// The message is queued to be sent again later instead.
    public let isRetried: Bool
    /// A reaction this device withdrew unsent.
    public let isWithdrawnReaction: Bool
    public init(chatID: String, messageID: String?, rejection: String, revision: ReturnedRevision? = nil, isRetried: Bool = false,
                isWithdrawnReaction: Bool = false) {
        self.chatID = chatID; self.messageID = messageID; self.rejection = rejection; self.revision = revision; self.isRetried = isRetried
        self.isWithdrawnReaction = isWithdrawnReaction
    }

    /// A returned reaction or receipt only disappears.
    public var showsFailure: Bool { !isRetried && (messageID != nil || revision != nil || isWithdrawnReaction) }
}

/// An edit or unsend of ours that a server returned, so the message shows as it was.
public struct ReturnedRevision: Sendable, Equatable {
    /// The edited text; nil for an unsend.
    public let body: String?
    public let rejection: String
    public init(body: String?, rejection: String) { self.body = body; self.rejection = rejection }
}

extension MessageStore {
    /// A server returned one of our stanzas (`<message type='error'>`): the outbox message or update with wire id `wireID`
    /// becomes `failed` with `rejection` (an RFC 6120 condition, or `blocked`) whatever the stream acknowledgement said,
    /// since server acceptance was never delivery. A queued retry and a message the peer confirmed are left alone. A retry
    /// clears the reason but the row stays marked as returned, so the archived copy of the returned attempt never passes
    /// for the retry's acceptance. `firstOnly` (an archived bounce) skips a row ever returned. A returned reaction, edit or
    /// unsend stops showing until a retry. A `temporary` refusal queues a message again instead (`SendRetry`). Returns nil
    /// when nothing matched or the row already failed for this reason (a bounce redelivered on a resumed stream).
    @discardableResult public func rejectOutgoing(accountID: String, chatID: String, wireID: String, rejection: String, firstOnly: Bool = false,
                                                  temporary: Bool = false, now: Date = Date()) throws -> RejectedOutgoing? {
        try requireTransportOwnership()
        guard !accountID.isEmpty, !chatID.isEmpty, !wireID.isEmpty, wireID.utf8.count <= 1_024, (1...64).contains(rejection.utf8.count),
              rejection.utf8.allSatisfy({ (97...122).contains($0) || $0 == 45 }) else { throw MessageStoreError.invalidValue }
        let returned = try connection.transaction { () -> RejectedOutgoing? in
            let parameters: [Value] = [.text(rejection), .text(accountID), .text(wireID), .text(chatID), .integer(firstOnly ? 1 : 0)]
            let row = """
                account_id=?2 AND message_id=?3 AND (?5=0 OR returned=0)
                AND state IN ('submitting','unconfirmed','serverAccepted','failed')
                AND EXISTS (SELECT 1 FROM messages m WHERE m.account_id=?2 AND m.id=?3 AND m.chat_id=?4 AND m.outgoing=1 AND m.sender_id=?2
                    AND NOT EXISTS (SELECT 1 FROM message_events e WHERE e.account_id=?2 AND e.chat_id=?4 AND e.actor_id<>?2
                        AND e.kind IN ('delivered','displayed') AND e.target_wire_id IN (m.id, m.wire_id)))
                """
            if temporary, try queueReturnedAgain(row, parameters, now: now) {
                return RejectedOutgoing(chatID: chatID, messageID: wireID, rejection: rejection, isRetried: true)
            }
            try connection.execute("UPDATE outbox SET state='failed',attempt_id=NULL,rejection=?1,returned=1 WHERE " + row
                                   + " AND NOT (state='failed' AND rejection IS ?1)", parameters)
            if try connection.query("SELECT changes()").first?[0].integer == 1 {
                return RejectedOutgoing(chatID: chatID, messageID: wireID, rejection: rejection)
            }
            try connection.execute("""
                UPDATE outgoing_updates SET state='failed',attempt_id=NULL,rejection=?1,returned=1
                WHERE account_id=?2 AND id=?3 AND chat_id=?4 AND (?5=0 OR returned=0)
                AND state IN ('submitting','unconfirmed','serverAccepted','failed')
                AND NOT (state='failed' AND rejection IS ?1)
                AND NOT EXISTS (SELECT 1 FROM message_events e WHERE e.account_id=?2 AND e.chat_id=?4 AND e.actor_id<>?2
                    AND e.kind IN ('delivered','displayed') AND e.target_wire_id=?3)
                """, parameters)
            guard try connection.query("SELECT changes()").first?[0].integer == 1 else { return nil }
            try withdrawReturnedEvent(accountID: accountID, updateID: wireID)
            let target = try update(accountID: accountID, updateID: wireID)?.targetMessageID
            let revision = try target.flatMap { try returnedRevisions(accountID: accountID, chatID: chatID)[$0] }
            return RejectedOutgoing(chatID: chatID, messageID: nil, rejection: rejection, revision: revision)
        }
        if let returned, returned.isRetried || returned.showsFailure { sawReturn = true }
        return returned
    }

    /// `rejection` of an update made in OMEMO 2 whose chat went back to legacy OMEMO, where servers would read it.
    public static let olderEncryptionRejection = "older-encryption"

    /// Fails a queued update, which was never written, for `olderEncryptionRejection`; a reaction or unsend stops showing.
    /// Its row stays, so reading the chat again queues no other receipt. Nil when nothing the user did was undone.
    public func withdrawQueuedUpdate(accountID: String, updateID: String) throws -> RejectedOutgoing? {
        try requireTransportOwnership()
        let rejection = Self.olderEncryptionRejection
        let withdrawn = try connection.transaction { () -> RejectedOutgoing? in
            guard let update = try update(accountID: accountID, updateID: updateID), update.transportState == .queued else { return nil }
            try connection.execute("UPDATE outgoing_updates SET state='failed',wire=NULL,rejection=? WHERE account_id=? AND id=?",
                                   [.text(rejection), .text(accountID), .text(updateID)])
            guard update.kind == .reaction || update.kind == .retraction else { return nil }
            try withdrawReturnedEvent(accountID: accountID, updateID: updateID)
            let revision = try update.targetMessageID.flatMap { try returnedRevisions(accountID: accountID, chatID: update.chatID)[$0] }
            return RejectedOutgoing(chatID: update.chatID, messageID: nil, rejection: rejection, revision: update.kind == .retraction ? revision : nil,
                                    isWithdrawnReaction: update.kind == .reaction)
        }
        if withdrawn?.showsFailure == true { sawReturn = true }
        return withdrawn
    }

    /// Queued updates and those being written, by ID and by the message each is about.
    public func unsentUpdateNames(accountID: String) throws -> [(id: String, target: String)] {
        try connection.query("SELECT id,target_message_id FROM outgoing_updates WHERE account_id=? AND state IN ('queued','submitting')", [.text(accountID)])
            .map { ($0[0].string, $0[1].optionalString ?? "") }
    }

    /// By message, the newest edit or unsend when it was returned and nothing newer replaced it.
    public func returnedRevisions(accountID: String, chatID: String) throws -> [String: ReturnedRevision] {
        let rows = try connection.query("""
            SELECT u.target_message_id,u.kind,u.reactions_json,u.rejection FROM outgoing_updates u
            WHERE u.account_id=?1 AND u.state='failed' AND u.chat_id=?2 AND u.kind IN ('retraction','correction')
            AND u.rejection IS NOT NULL AND u.target_message_id IS NOT NULL
            AND NOT EXISTS (SELECT 1 FROM message_events e WHERE e.account_id=?1 AND e.chat_id=?2 AND e.actor_id=?1
                AND e.kind IN ('retraction','correction') AND e.updated_at>=u.created_at AND e.target_wire_id IN (
                    -- In a room an edit and an unsend name the same message differently.
                    SELECT u.target_wire_id UNION ALL SELECT wire_id FROM messages WHERE account_id=?1 AND id=u.target_message_id
                    UNION ALL SELECT stanza_id FROM group_message_references WHERE account_id=?1 AND room=?2 AND message_id=u.target_message_id))
            ORDER BY u.sequence
            """, [.text(accountID), .text(chatID)])
        return Dictionary(rows.map { row in
            (row[0].string, ReturnedRevision(body: row[1].string == "correction" ? row[2].optionalString.flatMap(MessageEvent.correctionBody) : nil,
                                             rejection: row[3].string))
        }, uniquingKeysWith: { _, newer in newer })
    }

    // Nothing is left to unsend when the message itself was returned, so it stays unsent here.
    func withdrawReturnedEvent(accountID: String, updateID: String) throws {
        try connection.execute("""
            DELETE FROM message_events WHERE account_id=?1 AND actor_id=?1 AND id=?2 AND NOT (kind='retraction' AND EXISTS (
                SELECT 1 FROM outgoing_updates u JOIN outbox o ON o.account_id=u.account_id AND o.message_id=u.target_message_id
                WHERE u.account_id=?1 AND u.id=?2 AND o.state='failed' AND o.returned=1))
            """, [.text(accountID), .text(updateID)])
    }

    // Our archive keeps what we sent before the server routes it, so a returned update has an archived copy too.
    func isReturnedUpdate(accountID: String, event: MessageEvent) throws -> Bool {
        guard event.actorID == accountID else { return false }
        return try !connection.query("SELECT 1 FROM outgoing_updates WHERE account_id=? AND id=? AND state='failed' AND returned=1",
                                     [.text(accountID), .text(event.id)]).isEmpty
    }
}

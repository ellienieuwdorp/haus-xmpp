import Foundation

// A `wait` error asks for the same stanza later (RFC 6120 §8.3.2). Each wait is as long as the tries so far took, and the
// last try goes out when `limit` has passed since the first return: when that one is returned too, the message fails.
enum SendRetry {
    static let shortestWait: TimeInterval = 15
    static let limit: TimeInterval = 600

    // Seconds since 1970, as stored: a `Date` made from them can be off by enough to put the first return after `now`.
    // Nil ends the tries, as does a clock set back behind the first return.
    static func next(firstReturn: TimeInterval, now: TimeInterval) -> TimeInterval? {
        let elapsed = now - firstReturn
        guard (0..<limit).contains(elapsed) else { return nil }
        return min(now + max(shortestWait, elapsed), firstReturn + limit)
    }

    static func migrate(_ connection: Connection) throws {
        for column in ["returned_at", "retry_at"]
        where try connection.query("SELECT 1 FROM pragma_table_info('outbox') WHERE name='\(column)'").isEmpty {
            try connection.execute("ALTER TABLE outbox ADD COLUMN \(column) REAL")
        }
    }
}

extension MessageStore {
    // Queues a returned message's saved ciphertext for its next try. False when it fails instead: the tries are over, it
    // failed already, it was edited or unsent, or no ciphertext was saved. `row` and its parameters as in `rejectOutgoing`.
    func queueReturnedAgain(_ row: String, _ parameters: [Value], now: Date) throws -> Bool {
        let sealed = row + """
             AND state<>'failed' AND EXISTS (SELECT 1 FROM encrypted_outbox e WHERE e.account_id=?2 AND e.message_id=?3)
             AND NOT EXISTS (SELECT 1 FROM outgoing_updates u WHERE u.account_id=?2 AND u.target_message_id=?3 AND u.kind IN ('retraction','correction'))
            """
        let now = now.timeIntervalSince1970
        guard let first = try connection.query("SELECT COALESCE(returned_at,?6) FROM outbox WHERE " + sealed, parameters + [.real(now)]).first?[0].double,
              let next = SendRetry.next(firstReturn: first, now: now) else { return false }
        try connection.execute("UPDATE outbox SET state='queued',attempt_id=NULL,rejection=?1,returned=1,returned_at=?6,retry_at=?7 WHERE " + sealed,
                               parameters + [.real(first), .real(next)])
        return true
    }

    /// Caller must explicitly warn that retry can duplicate a message already accepted remotely. A file failed by
    /// `resetEncryption` is refused: it would stay queued for good, since its key material can never be opened.
    public func retryOutgoing(accountID: String, messageID: String) throws {
        try requireTransportOwnership()
        return try connection.transaction {
            try connection.execute("""
                UPDATE outbox SET state='queued',attempt_id=NULL,rejection=NULL,returned_at=NULL,retry_at=NULL WHERE account_id=? AND message_id=?
                AND state IN ('unconfirmed','failed') AND rejection IS NOT ?
                """, [.text(accountID), .text(messageID), .text(Self.encryptionResetRejection)])
            guard try connection.query("SELECT changes()").first?[0].integer == 1 else {
                throw MessageStoreError.invalidTransition
            }
        }
    }

    // Sent again after its edit or unsend, the message would arrive as it was.
    func endRetries(accountID: String, messageID: String) throws {
        try connection.execute("UPDATE outbox SET state='failed' WHERE account_id=? AND message_id=? AND state='queued' AND retry_at IS NOT NULL",
                               [.text(accountID), .text(messageID)])
    }

    /// After a pass that tried `chatIDs`: returned messages due at `start` that it could not prepare get their next try,
    /// or fail with the reason they were returned for once the tries are over.
    public func postponeRetries(accountID: String, chatIDs: Set<String>, dueBy start: Date, now: Date = Date()) throws -> [RejectedOutgoing] {
        try Task.checkCancellation()
        try requireTransportOwnership()
        let now = now.timeIntervalSince1970
        return try connection.transaction {
            let rows = try connection.query("""
                SELECT m.id,m.chat_id,o.rejection,o.returned_at FROM outbox o JOIN messages m ON m.account_id=o.account_id AND m.id=o.message_id
                WHERE o.account_id=? AND o.state='queued' AND (o.retry_at<=? OR o.returned_at>?)
                """, [.text(accountID), .real(start.timeIntervalSince1970), .real(now)])
            var failed: [RejectedOutgoing] = []
            for row in rows where chatIDs.contains(row[1].string) {
                let next = SendRetry.next(firstReturn: row[3].double, now: now)
                try connection.execute("UPDATE outbox SET state=?,retry_at=? WHERE account_id=? AND message_id=?",
                                       [.text(next == nil ? "failed" : "queued"), next.map(Value.real) ?? .null,
                                        .text(accountID), row[0]])
                if next == nil { failed.append(RejectedOutgoing(chatID: row[1].string, messageID: row[0].string, rejection: row[2].string)) }
            }
            return failed
        }
    }

    /// When the next returned message may be sent again; nil when none waits. One that is overdue, as in a room not joined
    /// yet, asks less often the longer it waits.
    public func nextRetry(accountID: String, after now: Date = Date()) throws -> Date? {
        try connection.query("SELECT retry_at,returned_at FROM outbox WHERE account_id=? AND state='queued' AND retry_at IS NOT NULL", [.text(accountID)])
            .map { row in
                let due = Date(timeIntervalSince1970: row[0].double)
                return due > now ? due : now.addingTimeInterval(max(SendRetry.shortestWait, now.timeIntervalSince1970 - row[1].double))
            }.min()
    }

    /// Fails a queued message that no server would take, with the reason (an RFC 6120 condition). Nothing was sent, and
    /// a retry sends it as it was saved. False when it is no longer queued.
    public func failQueuedOutgoing(accountID: String, messageID: String, rejection: String) throws -> Bool {
        try requireTransportOwnership()
        return try connection.transaction {
            try connection.execute("UPDATE outbox SET state='failed',rejection=? WHERE account_id=? AND message_id=? AND state='queued'",
                                   [.text(rejection), .text(accountID), .text(messageID)])
            return try connection.query("SELECT changes()").first?[0].integer == 1
        }
    }
}

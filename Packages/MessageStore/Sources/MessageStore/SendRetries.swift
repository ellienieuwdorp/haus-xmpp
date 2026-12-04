import Foundation

// A `wait` error asks for the same stanza later (RFC 6120 §8.3.2). Each wait is as long as the tries so far took, and the
// last try goes out when `limit` has passed since the first return: when that one is returned too, the message fails.
enum SendRetry {
    static let shortestWait: TimeInterval = 15
    static let limit: TimeInterval = 600

    // Nil ends the tries, as does a clock set back behind the first return.
    static func next(firstReturn: Date, now: Date) -> Date? {
        let elapsed = now.timeIntervalSince(firstReturn)
        guard (0..<limit).contains(elapsed) else { return nil }
        return min(now.addingTimeInterval(max(shortestWait, elapsed)), firstReturn.addingTimeInterval(limit))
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
    // failed already, or no ciphertext was saved to send again. `row` selects it as `rejectOutgoing` does.
    func queueReturnedAgain(_ row: String, _ parameters: [Value], now: Date) throws -> Bool {
        let sealed = row + """
             AND state<>'failed' AND EXISTS (SELECT 1 FROM encrypted_outbox e WHERE e.account_id=outbox.account_id AND e.message_id=outbox.message_id)
            """
        guard let first = try connection.query("SELECT COALESCE(returned_at,?1) FROM outbox WHERE " + sealed,
                                               [.real(now.timeIntervalSince1970)] + parameters).first?[0].double,
              let next = SendRetry.next(firstReturn: Date(timeIntervalSince1970: first), now: now) else { return false }
        try connection.execute("UPDATE outbox SET state='queued',attempt_id=NULL,rejection=NULL,returned=1,returned_at=?6,retry_at=?1 WHERE " + sealed,
                               [.real(next.timeIntervalSince1970)] + parameters + [.real(first)])
        return true
    }

    /// When the next returned message may be sent again; nil when none waits for its time.
    public func nextRetry(accountID: String, after now: Date = Date()) throws -> Date? {
        guard case .real(let time)? = try connection.query("SELECT MIN(retry_at) FROM outbox WHERE account_id=? AND state='queued' AND retry_at>?",
                                                           [.text(accountID), .real(now.timeIntervalSince1970)]).first?[0] else { return nil }
        return Date(timeIntervalSince1970: time)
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

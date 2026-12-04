extension MessageStore {
    // The attempt of a queued row whose ciphertext no attempt may have written. Any other queued row keeps its exact
    // ciphertext, a retry's and one an older build sealed included.
    static let neverWritten = "never-written"

    // In the transaction that seals it.
    func markNeverWritten(accountID: String, messageID: String) throws {
        try connection.execute("UPDATE outbox SET attempt_id=? WHERE account_id=? AND message_id=?",
                               [.text(Self.neverWritten), .text(accountID), .text(messageID)])
    }

    /// Safe only when the caller knows no wire-send operation was invoked for this attempt.
    @discardableResult public func releaseUnsentSubmission(_ submission: OutboxSubmission) throws -> Bool {
        try requireTransportOwnership()
        return try connection.transaction {
            try connection.execute("""
                UPDATE outbox SET state='queued',attempt_id=?
                WHERE account_id=? AND message_id=? AND state='submitting' AND attempt_id=?
                """, [submission.isFirstAttempt ? .text(Self.neverWritten) : .null, .text(submission.message.accountID),
                      .text(submission.message.id), .text(submission.attemptID)])
            return try connection.query("SELECT changes()").first?[0].integer == 1
        }
    }

    /// Drops the ciphertext of a queued message that was never written, so it can be sealed again for other recipients.
    /// False for any other message.
    public func discardUnsentCiphertext(accountID: String, messageID: String) throws -> Bool {
        try requireTransportOwnership()
        return try connection.transaction {
            try connection.execute("""
                DELETE FROM encrypted_outbox WHERE account_id=?1 AND message_id=?2 AND EXISTS
                (SELECT 1 FROM outbox WHERE account_id=?1 AND message_id=?2 AND state='queued' AND attempt_id=?3)
                """, [.text(accountID), .text(messageID), .text(Self.neverWritten)])
            return try connection.query("SELECT changes()").first?[0].integer == 1
        }
    }
}

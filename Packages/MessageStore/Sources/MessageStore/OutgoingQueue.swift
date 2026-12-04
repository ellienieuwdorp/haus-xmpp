extension MessageStore {
    /// Atomically saves the message and queued work before any socket operation.
    /// The supplied message ID must also be the stable outgoing stanza/origin ID.
    /// Repeating an enqueue never resets an existing transport attempt.
    /// `clearsDraft` removes the chat's draft in the same transaction, so the text is never both sent and unsent.
    /// `authorize` runs inside the transaction: a sign-out it doesn't see yet finds the message committed (`finishWrites`).
    @discardableResult public func enqueueOutgoing(_ message: StoredMessage, clearsDraft: Bool = false,
                                                   authorize: @Sendable () throws -> Void = {}) throws -> Bool {
        guard message.isOutgoing, !message.body.isEmpty || message.attachment != nil, message.body.utf8.count <= 65_536,
              message.attachment.map({ $0.uploadState != nil }) ?? true else { throw MessageStoreError.invalidValue }
        return try connection.transaction {
            try authorize()
            let inserted = try insertMessageInTransaction(message)
            let existing = try connection.query("SELECT state FROM outbox WHERE account_id=? AND message_id=?",
                                                [.text(message.accountID), .text(message.id)])
            if !inserted && existing.isEmpty {
                // An older message may already have been sent. Enqueue must not silently replay it.
                throw MessageStoreError.invalidTransition
            }
            if inserted {
                try connection.execute("INSERT INTO outbox(account_id,message_id,state) VALUES(?,?,'queued')",
                                       [.text(message.accountID), .text(message.id)])
                if clearsDraft { try saveDraft(accountID: message.accountID, chatID: message.chatID, text: nil) }
            }
            return inserted
        }
    }

    /// Returns once every write transaction already begun, in any process, has ended. Needs no transport lease.
    public func finishWrites() throws { try connection.transaction {} }
}

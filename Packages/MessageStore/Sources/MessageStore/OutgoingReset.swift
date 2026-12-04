extension MessageStore {
    /// `rejection` of a message or edit that needs keys lost when encryption was set up again. `retryOutgoing` refuses it;
    /// only a new message sends it.
    public static let encryptionResetRejection = "encryption-reset"

    /// Queued messages whose file can no longer be sent once the wrapping key is lost, for the recovery screen.
    public func unsendableFileCount(accountID: String) throws -> Int {
        try connection.query("SELECT COUNT(*) FROM outbox o WHERE o.state='queued' AND \(Self.hasFile)", [.text(accountID)]).first?[0].integer ?? 0
    }

    // The lost key sealed every file's key material.
    private static let hasFile = """
        o.account_id=?1 AND EXISTS (SELECT 1 FROM attachments a WHERE a.account_id=o.account_id AND a.message_id=o.message_id)
        """

    // In `resetEncryption`'s transaction. Other ciphertext stays for the archive to recognise; the outbox settles it before
    // anything is sent.
    func resetOutgoing(accountID: String) throws {
        let account = Value.text(accountID), rejection = Value.text(Self.encryptionResetRejection)
        try connection.execute("""
            UPDATE outbox SET state='failed',attempt_id=NULL,rejection=?2
            WHERE sequence IN (SELECT o.sequence FROM outbox o WHERE o.state IN ('queued','failed') AND \(Self.hasFile))
            """, [account, rejection])
        try connection.execute("DELETE FROM outgoing_updates WHERE account_id=? AND state='queued' AND kind='keyTransport'", [account])
        let captions = try connection.query("""
            SELECT u.id FROM outgoing_updates u JOIN attachments a ON a.account_id=u.account_id AND a.message_id=u.target_message_id
            WHERE u.account_id=? AND u.state='queued' AND u.kind='correction'
            """, [account])
        for id in captions.map({ $0[0].string }) {
            try connection.execute("UPDATE outgoing_updates SET state='failed',rejection=? WHERE account_id=? AND id=?", [rejection, account, .text(id)])
            try withdrawReturnedEvent(accountID: accountID, updateID: id)
        }
    }
}

extension MessageStore {
    /// The account's unsent texts by chat.
    public func drafts(accountID: String) throws -> [String: String] {
        let rows = try connection.query("SELECT id,draft FROM chats WHERE account_id=? AND draft IS NOT NULL", [.text(accountID)])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0[0].string, $0[1].string) })
    }

    /// Keeps `text` as the chat's unsent text; nil removes it. Needs no transport lease. A chat the account doesn't have
    /// is left alone, so a late write never brings back an erased account.
    public func saveDraft(accountID: String, chatID: String, text: String?) throws {
        try connection.execute("UPDATE chats SET draft=?1 WHERE account_id=?2 AND id=?3 AND draft IS NOT ?1",
                               [text.map(Value.text) ?? .null, .text(accountID), .text(chatID)])
    }
}

enum Drafts {
    static func migrate(_ connection: Connection) throws {
        guard try connection.query("SELECT 1 FROM pragma_table_info('chats') WHERE name='draft'").isEmpty else { return }
        try connection.execute("ALTER TABLE chats ADD COLUMN draft TEXT")
    }
}

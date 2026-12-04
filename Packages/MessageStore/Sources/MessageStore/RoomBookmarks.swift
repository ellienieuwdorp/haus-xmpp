enum RoomBookmarks {
    // `chats.bookmark` is 1 for a room whose XEP-0402 entry has the account in it, 0 once another device left it, else NULL.
    static func migrate(_ connection: Connection) throws {
        guard try connection.query("SELECT 1 FROM pragma_table_info('chats') WHERE name='bookmark'").isEmpty else { return }
        try connection.execute("ALTER TABLE chats ADD COLUMN bookmark INTEGER")
    }
}

extension MessageStore {
    /// Rooms seen on the account's bookmark list: true while it is in them, false once another device left.
    public func roomBookmarks(accountID: String) throws -> [String: Bool] {
        let rows = try connection.query("SELECT id,bookmark FROM chats WHERE account_id=? AND bookmark IS NOT NULL", [.text(accountID)])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0[0].string, $0[1].integer == 1) })
    }

    /// Nil forgets what is known. A room without a chat is ignored.
    public func setRoomBookmark(accountID: String, room: String, _ joined: Bool?) throws {
        try connection.execute("UPDATE chats SET bookmark=? WHERE account_id=? AND id=?",
                               [joined.map { .integer($0 ? 1 : 0) } ?? .null, .text(accountID), .text(room)])
    }
}

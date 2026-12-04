enum RoomDetails {
    static func migrate(_ connection: Connection) throws {
        for column in ["room_name", "room_subject"] where try connection.query("SELECT 1 FROM pragma_table_info('chats') WHERE name='\(column)'").isEmpty {
            try connection.execute("ALTER TABLE chats ADD COLUMN \(column) TEXT")
        }
    }
}

extension MessageStore {
    /// Keeps what a room says about itself: nil leaves the stored value, an empty text removes it. The name replaces only a
    /// title taken from the address or from the room, so a name the user gave the room stays. True when something changed.
    @discardableResult public func setRoomDetails(accountID: String, room: String, name: String?, subject: String?) throws -> Bool {
        try connection.transaction {
            let key: [Value] = [.text(accountID), .text(room)]
            guard let row = try connection.query("SELECT title,room_name,room_subject FROM chats WHERE account_id=? AND id=?", key).first else { return false }
            let old = [row[0].string, row[1].optionalString ?? "", row[2].optionalString ?? ""]
            let name = name ?? old[1], localpart = String(room.prefix { $0 != "@" })
            let title = [room, localpart, old[1]].contains(old[0]) ? (name.isEmpty ? localpart : name) : old[0]
            let new = [title, name, subject ?? old[2]]
            guard new != old else { return false }
            try connection.execute("UPDATE chats SET title=?,room_name=NULLIF(?,''),room_subject=NULLIF(?,'') WHERE account_id=? AND id=?",
                                   new.map(Value.text) + key)
            return true
        }
    }

    public func roomSubjects(accountID: String) throws -> [String: String] {
        let rows = try connection.query("SELECT id,room_subject FROM chats WHERE account_id=? AND room_subject IS NOT NULL", [.text(accountID)])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0[0].string, $0[1].string) })
    }
}

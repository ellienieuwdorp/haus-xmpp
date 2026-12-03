import Foundation

/// How many chats one account can pin.
public enum PinLimit {
    public static let max = 9
}

/// What `MessageStore.pin` did.
public enum PinOutcome: Sendable, Equatable {
    /// Pinned after the other pins, at this zero-based place.
    case pinned(Int)
    case alreadyPinned
    /// The account already pins `PinLimit.max` chats; nothing changed.
    case limitReached
}

// `chats.pin_order` is NULL for an unpinned chat and runs 0..<n, without gaps or repeats, over an account's n pins.
enum Pins {
    // Schema v28: the order replaces the `pinned` flag. Flagged chats keep the order the chat list showed them in
    // (newest last message first, then by address).
    static func migrate(_ connection: Connection) throws {
        let columns = Set(try connection.query("SELECT name FROM pragma_table_info('chats')").map { $0[0].string })
        if !columns.contains("pin_order") {
            try connection.execute("ALTER TABLE chats ADD COLUMN pin_order INTEGER")
        }
        if columns.contains("pinned") {
            let flagged = try connection.query("""
                SELECT c.account_id,c.id FROM chats c WHERE c.pinned<>0 AND c.pin_order IS NULL
                ORDER BY c.account_id,(SELECT MAX(m.sent_at) FROM messages m WHERE m.account_id=c.account_id AND m.chat_id=c.id) DESC,c.id
                """)
            var next: [String: Int] = [:]
            for row in flagged {
                let position = next[row[0].string, default: 0]
                next[row[0].string] = position + 1
                try connection.execute("UPDATE chats SET pin_order=? WHERE account_id=? AND id=?", [.integer(position), row[0], row[1]])
            }
            try connection.execute("ALTER TABLE chats DROP COLUMN pinned")
        }
        try normalize(connection)
    }

    // Restores the invariant after a migration: merging two spellings of an address can repeat an order or leave a gap.
    // Ties keep address order; pins past `PinLimit.max` are dropped.
    static func normalize(_ connection: Connection) throws {
        let rows = try connection.query("SELECT account_id,id,pin_order FROM chats WHERE pin_order IS NOT NULL ORDER BY account_id,pin_order,id")
        var next: [String: Int] = [:]
        for row in rows {
            let position = next[row[0].string, default: 0]
            next[row[0].string] = position + 1
            guard position >= PinLimit.max || row[2].integer != position else { continue }
            try connection.execute("UPDATE chats SET pin_order=? WHERE account_id=? AND id=?",
                                   [position < PinLimit.max ? .integer(position) : .null, row[0], row[1]])
        }
    }

    static func ids(_ connection: Connection, accountID: String) throws -> [String] {
        try connection.query("SELECT id FROM chats WHERE account_id=? AND pin_order IS NOT NULL ORDER BY pin_order,id",
                             [.text(accountID)]).map { $0[0].string }
    }

    static func write(_ connection: Connection, accountID: String, _ ordered: [String]) throws {
        try connection.execute("UPDATE chats SET pin_order=NULL WHERE account_id=? AND pin_order IS NOT NULL", [.text(accountID)])
        for (position, chatID) in ordered.enumerated() {
            try connection.execute("UPDATE chats SET pin_order=? WHERE account_id=? AND id=?", [.integer(position), .text(accountID), .text(chatID)])
        }
    }
}

extension MessageStore {
    /// The account's pinned chats, first pin first.
    public func pinnedChatIDs(accountID: String) throws -> [String] {
        try Pins.ids(connection, accountID: accountID)
    }

    /// Pins a stored chat after the account's other pins. Throws `invalidValue` for a chat the account doesn't have.
    public func pin(accountID: String, chatID: String) throws -> PinOutcome {
        let connection = try connection
        return try connection.transaction {
            guard let row = try connection.query("SELECT pin_order FROM chats WHERE account_id=? AND id=?",
                                                 [.text(accountID), .text(chatID)]).first else { throw MessageStoreError.invalidValue }
            if case .integer = row[0] { return .alreadyPinned }
            let position = try Pins.ids(connection, accountID: accountID).count
            guard position < PinLimit.max else { return .limitReached }
            try connection.execute("UPDATE chats SET pin_order=? WHERE account_id=? AND id=?",
                                   [.integer(position), .text(accountID), .text(chatID)])
            return .pinned(position)
        }
    }

    /// Unpins the chat; the pins after it move up one place. A chat that isn't pinned is left alone.
    public func unpin(accountID: String, chatID: String) throws {
        let connection = try connection
        try connection.transaction {
            let pinned = try Pins.ids(connection, accountID: accountID)
            guard pinned.contains(chatID) else { return }
            try Pins.write(connection, accountID: accountID, pinned.filter { $0 != chatID })
        }
    }

    /// Reorders the account's pins. Throws `invalidValue`, changing nothing, unless `orderedChatIDs` holds exactly
    /// the current pins, each once.
    public func setPinOrder(accountID: String, orderedChatIDs: [String]) throws {
        let connection = try connection
        try connection.transaction {
            let pinned = try Pins.ids(connection, accountID: accountID)
            guard orderedChatIDs.count == pinned.count, Set(orderedChatIDs) == Set(pinned) else { throw MessageStoreError.invalidValue }
            try Pins.write(connection, accountID: accountID, orderedChatIDs)
        }
    }
}

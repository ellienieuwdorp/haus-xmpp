import Foundation

/// What the user decided about a chat someone else started. A chat the user started or wrote in has none.
public enum MessageRequest: Sendable, Equatable {
    case pending
}

extension MessageRequest {
    // `chats.request` is NULL for a chat the user takes part in and 0 for a pending request.
    static func migrate(_ connection: Connection) throws {
        guard try connection.query("SELECT 1 FROM pragma_table_info('chats') WHERE name='request'").isEmpty else { return }
        try connection.execute("ALTER TABLE chats ADD COLUMN request REAL")
        // A room's messages come from its members, never from the room's own address.
        try connection.execute("""
            UPDATE chats SET request=0 WHERE id<>account_id
            AND NOT EXISTS (SELECT 1 FROM messages m WHERE m.account_id=chats.account_id AND m.chat_id=chats.id
                            AND (m.outgoing=1 OR m.sender_id<>chats.id))
            AND (EXISTS (SELECT 1 FROM messages m WHERE m.account_id=chats.account_id AND m.chat_id=chats.id)
                 OR EXISTS (SELECT 1 FROM pending_encrypted_inbox p WHERE p.account_id=chats.account_id AND p.sender=chats.id))
            """)
    }
}

extension MessageStore {
    public func messageRequests(accountID: String) throws -> [String: MessageRequest] {
        let rows = try connection.query("SELECT id FROM chats WHERE account_id=? AND request IS NOT NULL", [.text(accountID)])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0[0].string, .pending) })
    }

    /// The user takes part in these chats from now on. Needs no transport lease.
    public func acceptRequests(accountID: String, chatIDs: [String]) throws {
        try connection.transaction { for chatID in chatIDs { try acceptRequest(accountID: accountID, chatID: chatID) } }
    }

    func acceptRequest(accountID: String, chatID: String) throws {
        try connection.execute("UPDATE chats SET request=NULL WHERE account_id=? AND id=? AND request IS NOT NULL", [.text(accountID), .text(chatID)])
    }

    // Adds the chat a received or copied message belongs to. What someone else sends to a new direct chat is a message
    // request; our own message, from any device, takes the chat up.
    func openChat(accountID: String, chatID: String, senderID: String, isOutgoing: Bool) throws {
        let isRequest = !isOutgoing && senderID == chatID && senderID != accountID
        try connection.execute("INSERT INTO chats(account_id,id,title,request) VALUES(?1,?2,?2,?3) ON CONFLICT(account_id,id) DO NOTHING",
                               [.text(accountID), .text(chatID), isRequest ? .real(0) : .null])
        if isOutgoing { try acceptRequest(accountID: accountID, chatID: chatID) }
    }
}

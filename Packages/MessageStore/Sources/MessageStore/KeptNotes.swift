import Foundation

extension StoredMessage {
    /// `encryptionProfile` of a note to self that no other own device could read: never sent, never encrypted on the
    /// wire (`MessageStore.keepQueuedNoteOnThisDevice`).
    public static let keptOnThisDevice = "local"
    public var isKeptOnThisDevice: Bool { encryptionProfile == Self.keptOnThisDevice }
}

extension MessageStore {
    /// Keeps a queued, unsealed note in the account's own chat on this device: its outbox row goes and the message is
    /// marked `StoredMessage.keptOnThisDevice`, so nothing is ever sealed, sent or replayed for it. Repeating it is a
    /// no-op; any other message is refused.
    public func keepQueuedNoteOnThisDevice(accountID: String, messageID: String) throws {
        let key: [Value] = [.text(accountID), .text(messageID)]
        try connection.transaction {
            let row = try connection.query("SELECT chat_id,outgoing,encryption_profile FROM messages WHERE account_id=? AND id=?", key).first
            guard let row, row[0].string == accountID, row[1].integer == 1 else { throw MessageStoreError.invalidTransition }
            if row[2].optionalString == StoredMessage.keptOnThisDevice { return }
            guard try encryptedOutgoing(accountID: accountID, messageID: messageID) == nil,
                  try connection.query("SELECT state FROM outbox WHERE account_id=? AND message_id=?", key).first?[0].string == "queued"
            else { throw MessageStoreError.invalidTransition }
            try connection.execute("DELETE FROM outbox WHERE account_id=? AND message_id=?", key)
            try connection.execute("UPDATE messages SET encryption_profile=?,wire_id=NULL,wire_id_authenticated=0 WHERE account_id=? AND id=?",
                                   [.text(StoredMessage.keptOnThisDevice)] + key)
        }
    }
}

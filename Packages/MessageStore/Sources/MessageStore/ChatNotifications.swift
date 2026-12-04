import Foundation

/// Which incoming messages of a chat may alert. Local only: never sent to the server.
public enum ChatNotificationLevel: String, Sendable, Equatable, CaseIterable {
    case all
    /// Groups only: a message that mentions this account (see `Mention`).
    case mentions
}

/// A chat's notification choice. `mutedUntil` overrides the level while it lies in the future; an expired mute
/// reads as unmuted without anyone clearing it.
public struct ChatNotificationSetting: Sendable, Equatable {
    public var level: ChatNotificationLevel
    /// Nil when not muted. `ChatNotificationSetting.always` (a far-future instant) means muted until unmuted.
    public var mutedUntil: Date?

    /// The stored instant for "muted until I unmute": 3000-01-01T00:00:00Z. Any later instant also reads as always.
    public static let always = Date(timeIntervalSince1970: 32_503_680_000)

    public init(level: ChatNotificationLevel = .all, mutedUntil: Date? = nil) {
        self.level = level
        self.mutedUntil = mutedUntil
    }

    public func isMuted(at now: Date = Date()) -> Bool { mutedUntil.map { $0 > now } ?? false }
    public var isMutedAlways: Bool { mutedUntil.map { $0 >= Self.always } ?? false }
}

/// The user is mentioned when the text names them (room nickname, account localpart or bare JID), case-insensitively
/// on word boundaries. A text naming more than `massMentionLimit` room members, the user included, is a mass mention
/// and does not count.
public enum Mention {
    public static let massMentionLimit = 5

    /// - Parameters:
    ///   - account: the account's bare JID.
    ///   - nickname: the account's own nickname in this room, when known.
    ///   - members: the room's members as bare JIDs; the account may be among them.
    public static func mentions(_ text: String, account: String, nickname: String?, members: [String]) -> Bool {
        let own = names(jid: account) + [nickname].compactMap { $0 }
        guard own.contains(where: { names($0, in: text) }) else { return false }
        return namedOthers(in: text, account: account, ownNames: own, members: members) + 1 <= massMentionLimit
    }

    // Unread messages from before the column; their rooms' members at the time are unknown, so mass mentions count too.
    static func migrate(_ connection: Connection) throws {
        try connection.execute("CREATE INDEX IF NOT EXISTS retractions ON message_events(account_id) WHERE kind='retraction'")
        guard try connection.query("SELECT 1 FROM pragma_table_info('messages') WHERE name='mentions_account'").isEmpty else { return }
        try connection.execute("ALTER TABLE messages ADD COLUMN mentions_account INTEGER NOT NULL DEFAULT 0")
        let unread = try connection.query("""
            SELECT m.account_id,m.id,m.body,c.room_nickname FROM chats c JOIN messages m ON m.account_id=c.account_id AND m.chat_id=c.id
            \(MessageStore.readJoins) WHERE m.outgoing=0 AND m.sender_id NOT IN (m.account_id,m.chat_id) AND \(MessageStore.unreadCondition)
            """)
        for row in unread where mentions(row[2].string, account: row[0].string, nickname: row[3].optionalString, members: []) {
            try connection.execute("UPDATE messages SET mentions_account=1 WHERE account_id=? AND id=?", Array(row.prefix(2)))
        }
    }

    // A name equal to one of the user's own (`me` for both me@a and me@b) counts for the user alone. A localpart shared
    // by several other members counts once, and not at all when one of them is already named by full address.
    static func namedOthers(in text: String, account: String, ownNames: [String], members: [String]) -> Int {
        let own = Set(ownNames.map { $0.lowercased() })
        let others = Set(members.map { $0.lowercased() }).subtracting([account.lowercased()])
        let byAddress = others.filter { names($0, in: text) }
        let addressedLocalparts = Set(byAddress.compactMap { names(jid: $0).count == 2 ? names(jid: $0)[0] : nil })
        let byLocalpart = Set(others.subtracting(byAddress).compactMap { member -> String? in
            let parts = names(jid: member)
            guard parts.count == 2 else { return nil }
            let localpart = parts[0]
            guard !own.contains(localpart), !addressedLocalparts.contains(localpart), names(localpart, in: text) else { return nil }
            return localpart
        })
        return byAddress.count + byLocalpart.count
    }

    static func names(jid: String) -> [String] {
        guard let at = jid.firstIndex(of: "@") else { return [jid] }
        return [String(jid[..<at]), jid]
    }

    // Names shorter than two characters never match: a one-letter localpart would match ordinary words.
    static func names(_ name: String, in text: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count >= 2 else { return false }
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: name, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            if !isWordCharacter(before), !isWordCharacter(after) { return true }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    private static func isWordCharacter(_ character: Character?) -> Bool {
        guard let character else { return false }
        return character.isLetter || character.isNumber || character == "_"
    }
}

extension MessageStore {
    // Alerts and the badge share this answer, given as the message commits: the room's members are known only then.
    func recordMention(in message: StoredMessage, groupMembers: [String]) throws {
        let nickname = try groupNickname(accountID: message.accountID, room: message.chatID)
        guard Mention.mentions(message.body, account: message.accountID, nickname: nickname, members: groupMembers) else { return }
        try connection.execute("UPDATE messages SET mentions_account=1 WHERE account_id=? AND id=?", [.text(message.accountID), .text(message.id)])
    }

    func mentionsAccount(_ message: StoredMessage) throws -> Bool {
        try !connection.query("SELECT 1 FROM messages WHERE account_id=? AND id=? AND mentions_account=1",
                              [.text(message.accountID), .text(message.id)]).isEmpty
    }
}

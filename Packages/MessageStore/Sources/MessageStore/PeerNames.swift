import Foundation
import XMPPProtocol

/// What the account calls other people, one rank for every place that shows a name: a linked contact, the stored chat
/// title, the roster, what the person published, their nickname in the room, and the address's local part.
public struct PeerNames: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        case roster, published
        /// A room's bare address.
        case room(String)

        var key: String {
            switch self {
            case .roster: "roster"
            case .published: "published"
            case .room(let room): room
            }
        }
    }

    /// Linked contacts' names by address.
    public var contacts: [String: String] = [:]
    var titles: [String: String] = [:]
    var chosen: [String: [String: String]] = [:]

    public init(contacts: [String: String] = [:]) { self.contacts = contacts }

    public func name(of address: String, in room: String? = nil) -> String? {
        given(to: address) ?? chosen[Source.published.key]?[address] ?? room.flatMap { chosen[$0]?[address] }
    }

    // A name the account's owner decided on, which nobody else can take.
    private func given(to address: String) -> String? { contacts[address] ?? titles[address] ?? chosen[Source.roster.key]?[address] }

    /// Everyone who has been in a room, and `people`, as shown there. Those who would show the same name get their
    /// address beside it, except the one person the account's owner named so.
    public func names(in room: String, including people: some Sequence<String> = []) -> [String: String] {
        let everyone = Set(chosen[room, default: [:]].keys).union(people)
        let known = everyone.map { (person: $0, name: name(of: $0, in: room) ?? Self.fallback(for: $0)) }
        var names = Dictionary(uniqueKeysWithValues: known.map { ($0.person, $0.name) })
        for (look, alike) in Dictionary(grouping: known, by: { Self.look(of: $0.name) }) where alike.count > 1 || look == Self.own {
            let named = alike.filter { given(to: $0.person) != nil }.map(\.person)
            for (person, name) in alike where look == Self.own || named != [person] { names[person] = "\(name.prefix(20)) (\(person))" }
        }
        return names
    }

    /// An address's local part, or the nickname in a room occupant's.
    public static func fallback(for address: String) -> String {
        if let slash = address.firstIndex(of: "/"), let nickname = clean(String(address[address.index(after: slash)...])) { return nickname }
        return address.split(separator: "@", maxSplits: 1).first.map(String.init) ?? address
    }

    // How the account's own messages are named.
    private static let own = look(of: "You")

    private static func look(of name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace }))
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    static let maximumLength = 40
    private static let maximumBytes = 160, maximumMarks = 3

    // One line of visible text: nothing that reorders, hides or piles up over its surroundings. Joiners and variation
    // selectors stay, since scripts and emoji need them.
    static func clean(_ text: String) -> String? {
        var kept = String.UnicodeScalarView(), marks = 0
        for scalar in text.unicodeScalars.prefix(1_024) {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator: kept.append(" ")
            case .surrogate, .privateUse, .unassigned: continue
            case .nonspacingMark, .enclosingMark:
                marks += 1
                if marks > maximumMarks { continue }
                kept.append(scalar)
                continue
            default:
                guard !scalar.properties.isDefaultIgnorableCodePoint || scalar == "\u{200C}" || scalar == "\u{200D}" else { continue }
                // A blank Braille pattern draws nothing.
                kept.append(scalar == "\u{2800}" ? " " : scalar)
            }
            marks = 0
        }
        var name = "", bytes = 0
        for character in String(kept).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(maximumLength) {
            bytes += character.utf8.count
            guard bytes <= maximumBytes else { break }
            name.append(character)
        }
        return look(of: name).isEmpty ? nil : name.trimmingCharacters(in: .whitespaces)
    }

    // An address as a name would pass for the address itself.
    static func cleanNickname(_ text: String) -> String? {
        clean(text).flatMap { $0.precomposedStringWithCompatibilityMapping.dropFirst().contains("@") ? nil : $0 }
    }

    static func createTable(_ connection: Connection) throws {
        try connection.execute("""
            CREATE TABLE IF NOT EXISTS peer_names (
                account_id TEXT NOT NULL, source TEXT NOT NULL, jid TEXT NOT NULL, name TEXT NOT NULL,
                PRIMARY KEY(account_id, source, jid)
            ) WITHOUT ROWID
            """)
    }
}

extension MessageStore {
    public func peerNames(accountID: String) throws -> PeerNames {
        var names = PeerNames()
        for row in try connection.query("SELECT jid,display_name FROM contact_links WHERE account_id=? AND display_name IS NOT NULL", [.text(accountID)]) {
            let name = row[1].string
            if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { names.contacts[row[0].string] = name }
        }
        for row in try connection.query("SELECT id,title FROM chats WHERE account_id=? AND title<>id AND title<>''", [.text(accountID)]) {
            names.titles[row[0].string] = row[1].string
        }
        for row in try connection.query("SELECT source,jid,name FROM peer_names WHERE account_id=?", [.text(accountID)]) {
            names.chosen[row[0].string, default: [:]][row[1].string] = row[2].string
        }
        return names
    }

    /// A nil name forgets the person's; `replacingAll` also forgets those of everyone not listed. Returns whether a name
    /// changed.
    @discardableResult
    public func savePeerNames(accountID: String, from source: PeerNames.Source, _ names: [String: String?], replacingAll: Bool = false) throws -> Bool {
        guard !accountID.isEmpty else { throw MessageStoreError.invalidValue }
        return try connection.transaction {
            let key: [Value] = [.text(accountID), .text(source.key)]
            let stored = Dictionary(uniqueKeysWithValues: try connection.query("SELECT jid,name FROM peer_names WHERE account_id=? AND source=?", key)
                .map { ($0[0].string, $0[1].string) })
            var wanted = replacingAll ? [:] : stored
            for (jid, name) in names where jid != accountID {
                wanted[jid] = name.flatMap { source == .roster ? PeerNames.clean($0) : PeerNames.cleanNickname($0) }.flatMap { $0 == jid ? nil : $0 }
            }
            guard wanted != stored else { return false }
            for jid in stored.keys where wanted[jid] == nil {
                try connection.execute("DELETE FROM peer_names WHERE account_id=? AND source=? AND jid=?", key + [.text(jid)])
            }
            for (jid, name) in wanted where stored[jid] != name {
                try connection.execute("INSERT OR REPLACE INTO peer_names(account_id,source,jid,name) VALUES(?,?,?,?)", key + [.text(jid), .text(name)])
            }
            return true
        }
    }

    // A linked contact's photo goes ahead of the chat's avatar; the contact only while the app can read it.
    func participant(accountID: String, id: String, name: String?) throws -> NotificationParticipant {
        let row = try connection.query("SELECT title,avatar_hash FROM chats WHERE account_id=? AND id=?", [.text(accountID), .text(id)]).first
        let link = try contactLink(accountID: accountID, jid: id)
        return NotificationParticipant(id: id, title: name ?? row?[0].string, avatarHash: ContactLink.avatarHash(verified: row?[1].optionalString, link: link),
                                       contactIdentifier: link?.usableContactIdentifier)
    }

    // The author, then the newest other speakers, never the account itself and at most eight; local knowledge only.
    func groupMembers(accountID: String, room: String, names: PeerNames, author: String) throws -> [NotificationParticipant] {
        let others = try connection.query("""
            SELECT sender_id FROM (SELECT sender_id,MAX(sent_at) AS newest FROM (
                SELECT sender_id,sent_at FROM messages WHERE account_id=?1 AND chat_id=?2 ORDER BY sent_at DESC,id DESC LIMIT 200)
            WHERE sender_id<>?1 AND sender_id<>?3 AND sender_id<>?2 GROUP BY sender_id) ORDER BY newest DESC,sender_id LIMIT 8
            """, [.text(accountID), .text(room), .text(author)]).map { $0[0].string }
        let shown = names.names(in: room, including: [author] + others)
        return try ([author] + others).map { try participant(accountID: accountID, id: $0, name: shown[$0]) }
    }
}

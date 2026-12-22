import Foundation

/// What a chat is searched for. A term matches as `localizedStandardContains` does: case and accents make no difference.
public struct ChatSearchQuery: Sendable, Hashable {
    public var term: String
    public var starredOnly: Bool

    public init(term: String = "", starredOnly: Bool = false) { self.term = term; self.starredOnly = starredOnly }

    public var isEmpty: Bool { term.isEmpty && !starredOnly }

    fileprivate func matches(_ row: SearchedRow) -> Bool {
        (!starredOnly || row.isStarred) && (term.isEmpty || row.body.localizedStandardContains(term))
    }
}

/// Every message of a chat a query matches, oldest first. Only a reference to each is held, so a term most of a long
/// chat contains stays cheap; `MessageStore.messages(accountID:chatID:hits:)` reads them.
public struct ChatSearchHits: Sendable, Equatable {
    public struct Hit: Sendable, Hashable { let row: Int }

    public let hits: [Hit]
    /// `MessageStore.chatRevision` as the search began.
    public let revision: Int

    public init(hits: [Hit], revision: Int) { self.hits = hits; self.revision = revision }
}

extension MessageStore {
    // Rows read in one turn of the store, so nothing else waits longer than a few milliseconds for a search.
    static let searchBatch = 1_000

    /// Searches every stored message of a chat by what it says now: with its sender's latest edit, and without text once
    /// unsent. No index: the chat is read once per search, newest first. The text is compared outside the store. A change
    /// made meanwhile may or may not be seen; `revision` then differs from the chat's.
    @concurrent public nonisolated func searchChat(accountID: String, chatID: String, _ query: ChatSearchQuery) async throws -> ChatSearchHits {
        let (revision, revised) = try await searchStart(accountID: accountID, chatID: chatID)
        var hits: [ChatSearchHits.Hit] = []
        var older: ChatLibraryCursor?
        repeat {
            try Task.checkCancellation()
            let rows = try await searchedRows(accountID: accountID, chatID: chatID, before: older, revised: revised)
            for row in rows where query.matches(row) { hits.append(.init(row: row.row)) }
            older = rows.count == Self.searchBatch ? rows.last?.position : nil
        } while older != nil
        return ChatSearchHits(hits: hits.reversed(), revision: revision)
    }

    /// The messages of some hits, in chronological order; one deleted since is absent. At most `chatWindowLimit`.
    public func messages(accountID: String, chatID: String, hits: ArraySlice<ChatSearchHits.Hit>) throws -> [StoredMessage] {
        let hits = hits.prefix(Self.chatWindowLimit)
        guard !hits.isEmpty else { return [] }
        // A unary `+` keeps the planner on the rows asked for.
        return try connection.query(Self.selectMessages + """
             WHERE messages.rowid IN (\(hits.map { _ in "?" }.joined(separator: ","))) AND +messages.account_id=? AND +chat_id=?
            ORDER BY sent_at, id
            """, hits.map { .integer($0.row) } + [.text(accountID), .text(chatID)]).map(Self.decodeRow)
    }

    // The messages an edit or a retraction may have changed: few, so the walk tests the stored text of all others.
    private func searchStart(accountID: String, chatID: String) throws -> (revision: Int, revised: Set<String>) {
        try trackChatChanges()
        try noteOtherWriters()
        let revised = try connection.query("""
            WITH targets AS MATERIALIZED (SELECT DISTINCT target_wire_id AS id FROM message_events
            WHERE account_id=?1 AND chat_id=?2 AND kind IN ('correction','retraction'))
            SELECT m.id FROM targets t CROSS JOIN messages m ON m.account_id=?1 AND m.chat_id=?2 AND m.wire_id=t.id
            UNION SELECT g.message_id FROM targets t CROSS JOIN group_message_references g ON g.account_id=?1 AND g.room=?2 AND g.stanza_id=t.id
            """, [.text(accountID), .text(chatID)])
        return (chatRevision(accountID: accountID, chatID: chatID), Set(revised.map { $0[0].string }))
    }

    private func searchedRows(accountID: String, chatID: String, before: ChatLibraryCursor?, revised: Set<String>) throws -> [SearchedRow] {
        let rows = try connection.query("""
            SELECT rowid,id,sent_at,starred,body,sender_id FROM messages
            WHERE account_id=? AND chat_id=?\(before == nil ? "" : " AND (sent_at, id) < (?, ?)") ORDER BY sent_at DESC, id DESC LIMIT \(Self.searchBatch)
            """, [.text(accountID), .text(chatID)] + (before.map(Self.position) ?? []))
        let changed = Set(rows.lazy.map { $0[1].string }.filter(revised.contains))
        let events = changed.isEmpty ? [:] : try eventsForChat(accountID: accountID, chatID: chatID, messageIDs: changed)
        return rows.map { row in
            let id = row[1].string, stored = row[4].string
            let body = events[id].map {
                StoredMessage(id: id, accountID: accountID, chatID: chatID, senderID: row[5].string, body: stored).applying($0).body
            }
            return SearchedRow(row: row[0].integer, position: ChatLibraryCursor(sentAt: Date(timeIntervalSince1970: row[2].double), id: id),
                               isStarred: row[3].integer != 0, body: body ?? stored)
        }
    }
}

private struct SearchedRow {
    let row: Int
    let position: ChatLibraryCursor
    let isStarred: Bool
    let body: String
}

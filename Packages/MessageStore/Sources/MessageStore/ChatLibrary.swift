import Foundation
import XMPPProtocol

/// Which of a chat's messages a library page lists. Retracted messages and unreadable placeholders never match.
public enum ChatLibraryKind: String, Sendable, CaseIterable {
    /// An attachment whose media type starts with `image/` or `video/`.
    case media
    /// Any other attachment.
    case documents
    /// No attachment, and the body as its sender now asserts it has a web link (`LinkDetection.previewableURLs`).
    case links
}

/// A position in a chat's timeline order: `sentAt`, then `id` for equal times, as `messages(before:)` pages.
public struct ChatLibraryCursor: Sendable, Hashable {
    public let sentAt: Date
    public let id: String

    public init(sentAt: Date, id: String) { self.sentAt = sentAt; self.id = id }
    public init(_ message: StoredMessage) { self.init(sentAt: message.sentAt, id: message.id) }
}

/// Which part of a chat's library a page covers. `limit` counts items, except for `around`, where it counts each side.
public enum ChatLibraryWindow: Sendable, Hashable {
    /// The newest items.
    case newest
    /// The newest items strictly older than the cursor.
    case before(ChatLibraryCursor)
    /// The oldest items strictly newer than the cursor.
    case after(ChatLibraryCursor)
    /// The message itself when it matches, with up to `limit` items on each side of it.
    case around(messageID: String)
    /// The newest items from `from` through `through`, both inclusive; nil leaves that end open. Refreshes a held window.
    case span(from: ChatLibraryCursor?, through: ChatLibraryCursor?)
}

/// Items in chronological order with retractions and corrections applied, and where to continue on each side.
/// `older` (pass it as `.before`) is nil once the walk reached the chat's oldest message, `newer` (as `.after`) once it
/// reached the newest. A side the window did not walk keeps the window's own cursor: `.before(c)` reports `newer` = c.
/// A walk stops after `MessageStore.chatLibraryScanLimit` rows, so a page can hold fewer than `limit` items while more
/// exist; its cursor then points past the rows it read.
public struct ChatLibraryPage: Sendable, Equatable {
    public var items: [StoredMessage]
    public var older: ChatLibraryCursor?
    public var newer: ChatLibraryCursor?

    public init(items: [StoredMessage], older: ChatLibraryCursor?, newer: ChatLibraryCursor?) {
        self.items = items; self.older = older; self.newer = newer
    }
}

extension MessageStore {
    /// Every room `setGroupNickname` kept a nickname for; an encryption reset does not forget them.
    public func roomsWithNickname(accountID: String) throws -> Set<String> {
        try Set(connection.query("SELECT id FROM chats WHERE account_id=? AND room_nickname IS NOT NULL", [.text(accountID)]).map { $0[0].string })
    }

    /// The most items one page returns; larger limits are capped.
    public static let chatLibraryLimit = 500
    /// The most rows one walk reads before it returns what matched so far.
    public static let chatLibraryScanLimit = 1_000

    /// One page of a chat's photos and videos, documents or links, paged by the `timeline` index. `.around` throws
    /// `invalidValue` when the message is not in this account's chat.
    public func chatLibrary(accountID: String, chatID: String, kind: ChatLibraryKind, window: ChatLibraryWindow = .newest,
                            limit: Int = 50) throws -> ChatLibraryPage {
        let limit = max(1, min(limit, Self.chatLibraryLimit))
        let walk = LibraryWalk(accountID: accountID, chatID: chatID, kind: kind)
        switch window {
        case .newest:
            let older = try scan(walk, olderFirst: true, start: nil, stop: nil, limit: limit)
            return ChatLibraryPage(items: older.items.reversed(), older: older.next, newer: nil)
        case .before(let cursor):
            let older = try scan(walk, olderFirst: true, start: .exclusive(cursor), stop: nil, limit: limit)
            return ChatLibraryPage(items: older.items.reversed(), older: older.next, newer: cursor)
        case .after(let cursor):
            let newer = try scan(walk, olderFirst: false, start: .exclusive(cursor), stop: nil, limit: limit)
            return ChatLibraryPage(items: newer.items, older: cursor, newer: newer.next)
        case .around(let messageID):
            guard let row = try connection.query("SELECT sent_at FROM messages WHERE account_id=? AND chat_id=? AND id=?",
                                                 [.text(accountID), .text(chatID), .text(messageID)]).first else { throw MessageStoreError.invalidValue }
            let anchor = ChatLibraryCursor(sentAt: Date(timeIntervalSince1970: row[0].double), id: messageID)
            let older = try scan(walk, olderFirst: true, start: .exclusive(anchor), stop: nil, limit: limit)
            let itself = try scan(walk, olderFirst: true, start: .inclusive(anchor), stop: anchor, limit: 1)
            let newer = try scan(walk, olderFirst: false, start: .exclusive(anchor), stop: nil, limit: limit)
            return ChatLibraryPage(items: older.items.reversed() + itself.items + newer.items, older: older.next, newer: newer.next)
        case .span(let from, let through):
            let span = try scan(walk, olderFirst: true, start: through.map(LibraryBound.inclusive), stop: from, limit: limit)
            return ChatLibraryPage(items: span.items.reversed(), older: span.reachedStop ? from : span.next, newer: through)
        }
    }

    /// How many rows the chat's library lists, every kind together, over its whole stored history. The store is held for
    /// `chatLibraryCountBatch` messages at a time and links are looked for outside it. A change made meanwhile may or
    /// may not be counted.
    public nonisolated func chatLibraryCount(accountID: String, chatID: String) async throws -> Int {
        var rows = 0
        var older: ChatLibraryCursor?
        repeat {
            try Task.checkCancellation()
            let part = try await libraryPart(accountID: accountID, chatID: chatID, before: older)
            rows += part.found.reduce(0) { $0 + $1.kind.rowCount(of: $1.message) }
            older = part.older
        } while older != nil
        return rows
    }

    // The library's messages among the newest `chatLibraryCountBatch` strictly older than `before`, with their events
    // applied and only the fields `rowCount` reads. `older` is nil once the chat's oldest message was read.
    func libraryPart(accountID: String, chatID: String, before: ChatLibraryCursor?) throws -> LibraryPart {
        let edge = try connection.query("""
            SELECT sent_at,id FROM messages WHERE account_id=? AND chat_id=?\(before == nil ? "" : " AND (sent_at, id) < (?, ?)")
            ORDER BY sent_at DESC, id DESC LIMIT 1 OFFSET \(Self.chatLibraryCountBatch - 1)
            """, [.text(accountID), .text(chatID)] + (before.map(Self.position) ?? [])).first
        let older = edge.map { ChatLibraryCursor(sentAt: Date(timeIntervalSince1970: $0[0].double), id: $0[1].string) }
        var found: [LibraryPart.Found] = []
        for kind in ChatLibraryKind.allCases {
            let sql = Self.chatLibrarySQL(kind: kind, olderFirst: true, bound: before == nil ? nil : false, stop: older != nil, select: """
                SELECT id,sender_id,body,(SELECT media_type FROM attachments a WHERE a.account_id=messages.account_id AND a.message_id=messages.id)
                FROM messages
                """)
            let values = [.text(accountID), .text(chatID)] + (before.map(Self.position) ?? []) + (older.map(Self.position) ?? [])
            for row in try connection.query(sql, values + [.integer(Self.chatLibraryCountBatch)]) {
                let attachment = row[3].optionalString.map { StoredAttachment(name: "", mediaType: $0, size: 0, hash: "", secret: Data()) }
                found.append((kind, StoredMessage(id: row[0].string, accountID: accountID, chatID: chatID, senderID: row[1].string,
                                                  body: row[2].string, attachment: attachment)))
            }
        }
        let events = try eventsForChat(accountID: accountID, chatID: chatID, messageIDs: Set(found.map(\.message.id)))
        return LibraryPart(found: found.map { ($0.kind, $0.message.applying(events[$0.message.id] ?? [])) }, older: older)
    }

    // Walks matching rows from `start` towards older (or newer) messages, never beyond `stop` (inclusive), until
    // `limit` items match, the rows run out or the scan limit is reached. Items come in walking order.
    private func scan(_ walk: LibraryWalk, olderFirst: Bool, start: LibraryBound?, stop: ChatLibraryCursor?, limit: Int) throws -> LibraryScan {
        var items: [StoredMessage] = []
        var bound = start
        var scanned = 0
        while scanned < Self.chatLibraryScanLimit {
            let batch = min(Self.chatLibraryBatch, Self.chatLibraryScanLimit - scanned)
            let rows = try libraryRows(walk, olderFirst: olderFirst, bound: bound, stop: stop, limit: batch)
            scanned += rows.count
            let events = try eventsForChat(accountID: walk.accountID, chatID: walk.chatID, messageIDs: Set(rows.map(\.id)))
            for row in rows {
                let shown = row.applying(events[row.id] ?? [])
                guard walk.kind.matches(shown) else { continue }
                items.append(shown)
                // One more than asked proves more exist; the walk resumes from the last item returned.
                if items.count > limit {
                    items.removeLast()
                    return LibraryScan(items: items, next: items.last.map(ChatLibraryCursor.init), reachedStop: false)
                }
            }
            guard rows.count == batch, let last = rows.last else { return LibraryScan(items: items, next: nil, reachedStop: true) }
            bound = .exclusive(ChatLibraryCursor(last))
        }
        return LibraryScan(items: items, next: bound?.cursor, reachedStop: false)
    }

    private func libraryRows(_ walk: LibraryWalk, olderFirst: Bool, bound: LibraryBound?, stop: ChatLibraryCursor?, limit: Int) throws -> [StoredMessage] {
        var values: [Value] = [.text(walk.accountID), .text(walk.chatID)]
        if let bound { values += Self.position(bound.cursor) }
        if let stop { values += Self.position(stop) }
        values.append(.integer(limit))
        let sql = Self.chatLibrarySQL(kind: walk.kind, olderFirst: olderFirst, bound: bound.map { $0.isInclusive }, stop: stop != nil)
        return try connection.query(sql, values).map(Self.decodeRow)
    }

    private static func position(_ cursor: ChatLibraryCursor) -> [Value] {
        [.real(cursor.sentAt.timeIntervalSince1970), .text(cursor.id)]
    }

    private static let chatLibraryBatch = 200
    static let chatLibraryCountBatch = 500

    // `bound` is nil without a start, else whether the start row itself is included. The kind test is a correlated
    // subquery so the walk stays on the `timeline` index and its order; `links` only prefilters bodies that could hold a
    // web link (a scheme, a dotted name, or a dot before a non-ASCII name), or that a correction may have changed.
    static func chatLibrarySQL(kind: ChatLibraryKind, olderFirst: Bool, bound: Bool?, stop: Bool, select: String = selectMessages) -> String {
        let attachment = "SELECT 1 FROM attachments a WHERE a.account_id=messages.account_id AND a.message_id=messages.id"
        let visual = "substr(a.media_type,1,6) IN ('image/','video/')"
        let filter = switch kind {
        case .media: "EXISTS (\(attachment) AND \(visual))"
        case .documents: "EXISTS (\(attachment) AND NOT \(visual))"
        case .links: """
            NOT EXISTS (\(attachment)) AND (instr(body,'://')>0 OR body GLOB '*[A-Za-z0-9].[A-Za-z][A-Za-z]*' OR body GLOB '*.[^ -~]*'
            OR EXISTS (SELECT 1 FROM message_events e WHERE e.account_id=messages.account_id AND e.chat_id=messages.chat_id AND e.kind='correction'
            AND e.target_wire_id IN (messages.wire_id, (SELECT g.stanza_id FROM group_message_references g
            WHERE g.account_id=messages.account_id AND g.message_id=messages.id))))
            """
        }
        let (forward, backward) = olderFirst ? ("<", ">") : (">", "<")
        var sql = select + " WHERE messages.account_id=? AND chat_id=? AND unreadable_reason IS NULL AND \(filter)"
        // Row values, so SQLite seeks to the bound in the index instead of filtering every newer row.
        if let bound { sql += " AND (sent_at, id) \(forward)\(bound ? "=" : "") (?, ?)" }
        if stop { sql += " AND (sent_at, id) \(backward)= (?, ?)" }
        return sql + (olderFirst ? " ORDER BY sent_at DESC, id DESC" : " ORDER BY sent_at, id") + " LIMIT ?"
    }
}

struct LibraryPart {
    typealias Found = (kind: ChatLibraryKind, message: StoredMessage)
    let found: [Found]
    let older: ChatLibraryCursor?
}

private struct LibraryWalk {
    let accountID: String
    let chatID: String
    let kind: ChatLibraryKind
}

private enum LibraryBound {
    case inclusive(ChatLibraryCursor)
    case exclusive(ChatLibraryCursor)

    var cursor: ChatLibraryCursor { switch self { case .inclusive(let cursor), .exclusive(let cursor): cursor } }
    var isInclusive: Bool { if case .inclusive = self { true } else { false } }
}

private struct LibraryScan {
    let items: [StoredMessage]
    // Where to resume; nil when the rows ran out.
    let next: ChatLibraryCursor?
    // The rows ran out before `limit` items or the scan limit: everything up to the stop was read.
    let reachedStop: Bool
}

extension ChatLibraryKind {
    /// Whether a message, with its events applied, belongs to this kind.
    public func matches(_ message: StoredMessage) -> Bool { rowCount(of: message) > 0 }

    /// How many rows this kind lists for a message with its events applied: one for an attachment, one for each link,
    /// none when it does not belong.
    public func rowCount(of message: StoredMessage) -> Int {
        guard !message.isRetracted, message.unreadableReason == nil else { return 0 }
        switch self {
        case .media: return message.attachment.map { $0.isImage || $0.isVideo } ?? false ? 1 : 0
        case .documents: return message.attachment.map { !$0.isImage && !$0.isVideo } ?? false ? 1 : 0
        case .links: return message.attachment == nil ? LinkDetection.previewableURLs(in: message.body).count : 0
        }
    }
}

import Foundation
import Testing
@testable import MessageStore

private let account = "me@example.org"
private let peer = "peer@example.org"

private func file(_ name: String, _ mediaType: String) -> StoredAttachment {
    StoredAttachment(name: name, mediaType: mediaType, size: 1_000, hash: String(repeating: "a", count: 64), secret: Data([1]),
                     url: "https://files.example.org/" + name)
}

private func message(_ id: String, at time: TimeInterval, _ body: String = "", file attachment: StoredAttachment? = nil,
                     account owner: String = account, chat: String = peer) -> StoredMessage {
    StoredMessage(id: id, accountID: owner, chatID: chat, senderID: chat, body: body, sentAt: Date(timeIntervalSince1970: time),
                  wireID: "w-" + id, attachment: attachment)
}

private func photo(_ id: String, at time: TimeInterval, account owner: String = account, chat: String = peer) -> StoredMessage {
    message(id, at: time, file: file(id + ".jpg", "image/jpeg"), account: owner, chat: chat)
}

private func ids(_ page: ChatLibraryPage) -> [String] { page.items.map(\.id) }

@Test func eachKindListsOnlyItsMessagesOldestFirst() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer")]) { store, _ in
        for item in [
            message("video", at: 30, "At the lake", file: file("lake.mov", "video/quicktime")),
            message("photo", at: 10, file: file("boat.jpg", "image/jpeg")),
            message("pdf", at: 20, file: file("plan.pdf", "application/pdf")),
            message("audio", at: 40, file: file("note.m4a", "audio/mp4")),
            message("web", at: 50, "Look https://example.org/a"),
            message("bare", at: 60, "See example.com/trail later"),
            message("prose", at: 70, "No links here. None at all, e.g. this."),
            message("quoted", at: 80, "> https://example.org/old\nAgreed"),
            message("phone", at: 90, "Call +31 20 555 0134 or mail someone@example.org"),
            message("captioned", at: 100, "https://example.org/caption", file: file("c.png", "image/png")),
        ] { try await store.insertMessage(item) }
        _ = try await store.recordUnreadableMessage(UnreadableMessage(accountID: account, chatID: peer, senderID: peer, isOutgoing: false,
            sentAt: Date(timeIntervalSince1970: 55), reason: .decryptFailed, key: .archive(archive: account, id: "unreadable")))

        #expect(ids(try await store.chatLibrary(accountID: account, chatID: peer, kind: .media)) == ["photo", "video", "captioned"])
        #expect(ids(try await store.chatLibrary(accountID: account, chatID: peer, kind: .documents)) == ["pdf", "audio"])
        // A bare domain counts; prose, a link only in a quote, a phone number, a mail address and a captioned file do not.
        #expect(ids(try await store.chatLibrary(accountID: account, chatID: peer, kind: .links)) == ["web", "bare"])
        let page = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media)
        #expect(page.older == nil && page.newer == nil)
        #expect(page.items.last?.attachment?.mediaType == "image/png" && page.items.last?.body == "https://example.org/caption")
    }
}

@Test func pagesInBothDirectionsAreStableUnderEqualTimes() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer")]) { store, _ in
        // Six photos share one timestamp; the id orders them, as in the timeline.
        let order = ["p0", "t-a", "t-b", "t-c", "t-d", "t-e", "t-f", "p9"]
        for (index, id) in order.enumerated().reversed() {
            try await store.insertMessage(photo(id, at: id.hasPrefix("t-") ? 50 : Double(index * 10)))
            try await store.insertMessage(message("text-\(id)", at: 50, "between"))
        }
        var page = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, limit: 3)
        #expect(ids(page) == ["t-e", "t-f", "p9"] && page.newer == nil)
        var seen = ids(page)
        while let older = page.older {
            page = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, window: .before(older), limit: 3)
            #expect(page.newer == older)
            seen = ids(page) + seen
        }
        #expect(seen == order)

        let start = ChatLibraryCursor(sentAt: .distantPast, id: "")
        page = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, window: .after(start), limit: 3)
        var forward = ids(page)
        while let newer = page.newer {
            page = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, window: .after(newer), limit: 3)
            forward += ids(page)
        }
        #expect(forward == order)
    }
}

@Test func aroundCentresOnTheMessageAndOnlyInsideItsOwnChat() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer"), ("other@example.org", "Other")]) { store, _ in
        for index in 0..<9 { try await store.insertMessage(photo("p\(index)", at: 100)) }
        try await store.insertMessage(message("text", at: 100, "p4 is my favourite"))
        try await store.upsertChat(accountID: "else@example.org", chatID: peer, title: "Peer")
        try await store.insertMessage(photo("theirs", at: 100, account: "else@example.org"))

        let page = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, window: .around(messageID: "p4"), limit: 2)
        #expect(ids(page) == ["p2", "p3", "p4", "p5", "p6"])
        #expect(page.older == ChatLibraryCursor(page.items[0]) && page.newer == ChatLibraryCursor(page.items[4]))
        let edge = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, window: .around(messageID: "p8"), limit: 2)
        #expect(ids(edge) == ["p6", "p7", "p8"] && edge.newer == nil)
        // A message of another kind is a position only.
        let text = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, window: .around(messageID: "text"), limit: 1)
        #expect(ids(text) == ["p8"])
        // Another chat's or another account's message never positions a page.
        for (owner, chat, id) in [(account, "other@example.org", "p4"), ("else@example.org", peer, "p4"), (account, peer, "theirs")] {
            await #expect(throws: MessageStoreError.invalidValue) {
                try await store.chatLibrary(accountID: owner, chatID: chat, kind: .media, window: .around(messageID: id))
            }
        }
    }
}

@Test func retractionsAndCorrectionsApplyBeforeMatching() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer")]) { store, _ in
        try await store.insertMessage(photo("unsent", at: 10))
        try await store.insertMessage(photo("kept", at: 20))
        try await store.insertMessage(message("relinked", at: 30, "https://example.org/first"))
        try await store.insertMessage(message("unlinked", at: 40, "https://example.org/typo"))
        try await store.insertMessage(message("gained", at: 50, "hi"))
        func event(_ id: String, _ kind: MessageEventKind, target: String, actor: String = peer, body: String? = nil) throws -> MessageEvent {
            MessageEvent(id: id, chatID: peer, actorID: actor, targetWireID: "w-" + target, kind: kind,
                         payload: try body.map(MessageEvent.correctionPayload) ?? "{}", updatedAt: Date(timeIntervalSince1970: 100))
        }
        try await store.recordEvent(accountID: account, event: try event("r1", .retraction, target: "unsent"))
        // Only the sender may unsend.
        try await store.recordEvent(accountID: account, event: try event("r2", .retraction, target: "kept", actor: account))
        try await store.recordEvent(accountID: account, event: try event("c1", .correction, target: "relinked", body: "https://example.org/second"))
        try await store.recordEvent(accountID: account, event: try event("c2", .correction, target: "unlinked", body: "never mind"))
        try await store.recordEvent(accountID: account, event: try event("c3", .correction, target: "gained", body: "hi, example.net"))

        #expect(ids(try await store.chatLibrary(accountID: account, chatID: peer, kind: .media)) == ["kept"])
        let links = try await store.chatLibrary(accountID: account, chatID: peer, kind: .links)
        #expect(ids(links) == ["relinked", "gained"])
        #expect(links.items.map(\.body) == ["https://example.org/second", "hi, example.net"] && links.items.allSatisfy(\.isEdited))
    }
}

@Test func accountsAndChatsNeverLeakIntoEachOther() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer"), ("other@example.org", "Other")]) { store, _ in
        try await store.upsertChat(accountID: "else@example.org", chatID: peer, title: "Peer")
        try await store.insertMessage(photo("mine", at: 10))
        try await store.insertMessage(photo("other-chat", at: 20, chat: "other@example.org"))
        try await store.insertMessage(photo("other-account", at: 30, account: "else@example.org"))
        try await store.insertMessage(message("other-account-link", at: 40, "https://example.org", account: "else@example.org"))

        #expect(ids(try await store.chatLibrary(accountID: account, chatID: peer, kind: .media)) == ["mine"])
        #expect(ids(try await store.chatLibrary(accountID: account, chatID: peer, kind: .links)).isEmpty)
        #expect(ids(try await store.chatLibrary(accountID: "else@example.org", chatID: peer, kind: .media)) == ["other-account"])
        let span = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, window: .span(from: nil, through: nil))
        #expect(ids(span) == ["mine"])
    }
}

@Test func aSpanRefreshesAHeldWindowInPlace() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer")]) { store, _ in
        for index in 0..<6 { try await store.insertMessage(photo("p\(index)", at: Double(index * 10))) }
        let held = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, limit: 3)
        #expect(ids(held) == ["p3", "p4", "p5"])
        try await store.insertMessage(photo("p6", at: 60))
        try await store.recordEvent(accountID: account, event: MessageEvent(id: "r", chatID: peer, actorID: peer, targetWireID: "w-p4", kind: .retraction,
                                                                            payload: "{}", updatedAt: Date(timeIntervalSince1970: 70)))
        let refreshed = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, window: .span(from: held.older, through: nil), limit: 10)
        #expect(ids(refreshed) == ["p3", "p5", "p6"] && refreshed.older == held.older && refreshed.newer == nil)
        // A window in the middle keeps its upper end too.
        let middle = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media,
                                                 window: .span(from: ChatLibraryCursor(held.items[0]), through: ChatLibraryCursor(held.items[1])), limit: 10)
        #expect(ids(middle) == ["p3"] && middle.newer == ChatLibraryCursor(held.items[1]))
    }
}

@Test func limitsAreCappedAndALongWalkStopsWithACursor() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer")]) { store, url in
        // Rows written directly, many at once: the cap plus one photo, then more text that looks like a link than one walk reads.
        let photos = MessageStore.chatLibraryLimit + 1, texts = MessageStore.chatLibraryScanLimit + 10
        #expect(sqliteExecute(url: url, sql: """
            WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i < \(photos - 1))
            INSERT INTO messages(account_id,id,chat_id,sender_id,body,sent_at,outgoing) SELECT '\(account)','p'||i,'\(peer)','\(peer)','',i,0 FROM n;
            WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i < \(photos - 1))
            INSERT INTO attachments(account_id,message_id,name,media_type,size,hash,secret) SELECT '\(account)','p'||i,'p.jpg','image/jpeg',1,'',x'01' FROM n;
            WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i < \(texts - 1))
            INSERT INTO messages(account_id,id,chat_id,sender_id,body,sent_at,outgoing)
            SELECT '\(account)','t'||i,'\(peer)','\(peer)','ftp://example',10000+i,0 FROM n;
            """))
        let capped = try await store.chatLibrary(accountID: account, chatID: peer, kind: .media, limit: 10_000)
        #expect(capped.items.count == MessageStore.chatLibraryLimit && capped.older == ChatLibraryCursor(capped.items[0]))

        try await store.insertMessage(message("old-link", at: -1, "https://example.org"))
        // The newest rows only look like links: the walk returns nothing yet, with a cursor to continue from.
        let links = try await store.chatLibrary(accountID: account, chatID: peer, kind: .links)
        #expect(links.items.isEmpty)
        let rest = try await store.chatLibrary(accountID: account, chatID: peer, kind: .links, window: .before(try #require(links.older)))
        #expect(ids(rest) == ["old-link"] && rest.older == nil)
    }
}

@Test func everyWalkFollowsTheTimelineIndex() async throws {
    try await withEncryptedStore(account: account) { _, url in
        for kind in ChatLibraryKind.allCases {
            for olderFirst in [true, false] {
                for bound in [nil, true, false] {
                    for stop in [true, false] {
                        let sql = MessageStore.chatLibrarySQL(kind: kind, olderFirst: olderFirst, bound: bound, stop: stop)
                        let plan = sqliteRows(url: url, sql: "EXPLAIN QUERY PLAN " + sql).map { $0.last ?? "" }
                        let search = try #require(plan.first { $0.contains("SEARCH messages") }, "\(plan)")
                        #expect(search.contains("USING INDEX timeline (account_id=? AND chat_id=?"), "\(search)")
                        // A bound or a stop is a seek in the index, not a filter over every row.
                        #expect(search.contains("(sent_at,id)") == (bound != nil || stop), "\(search)")
                        #expect(!plan.contains { $0.contains("TEMP B-TREE") }, "\(kind): \(plan)")
                    }
                }
            }
        }
    }
}

// The rows the three lists show once every page is loaded.
private func listedRows(_ store: MessageStore, account owner: String = account, chat: String = peer) async throws -> Int {
    var rows = 0
    for kind in ChatLibraryKind.allCases {
        var window: ChatLibraryWindow? = .newest
        while let next = window {
            let page = try await store.chatLibrary(accountID: owner, chatID: chat, kind: kind, window: next, limit: 7)
            rows += page.items.reduce(0) { $0 + kind.rowCount(of: $1) }
            window = page.older.map { .before($0) }
        }
    }
    return rows
}

@Test func theCountIsEveryRowTheListsShow() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer"), ("other@example.org", "Other")]) { store, _ in
        #expect(try await store.chatLibraryCount(accountID: account, chatID: peer) == 0)
        try await store.upsertChat(accountID: "else@example.org", chatID: peer, title: "Peer")
        for item in [
            photo("photo", at: 10), photo("unsent", at: 11),
            message("pdf", at: 20, "https://example.org/caption", file: file("plan.pdf", "application/pdf")),
            // A repeated link is one row.
            message("three", at: 30, "https://example.org/a example.org/b https://example.org/a https://example.net"),
            message("trimmed", at: 40, "https://example.org/a https://example.org/b"),
            message("gained", at: 50, "hi"),
            message("prose", at: 60, "Nothing here. At all."),
            photo("other-chat", at: 70, chat: "other@example.org"),
            photo("other-account", at: 80, account: "else@example.org"),
        ] { try await store.insertMessage(item) }
        _ = try await store.recordUnreadableMessage(UnreadableMessage(accountID: account, chatID: peer, senderID: peer, isOutgoing: false,
            sentAt: Date(timeIntervalSince1970: 55), reason: .decryptFailed, key: .archive(archive: account, id: "unreadable")))
        // Three links and the two in `trimmed`, two photos and a document.
        #expect(try await store.chatLibraryCount(accountID: account, chatID: peer) == 8)
        #expect(try await listedRows(store) == 8)

        func revise(_ id: String, _ kind: MessageEventKind, body: String? = nil, actor: String = peer) async throws {
            let payload = try body.map(MessageEvent.correctionPayload) ?? "{}"
            try await store.recordEvent(accountID: account, event: MessageEvent(id: "e-\(id)-\(actor)", chatID: peer, actorID: actor, targetWireID: "w-" + id,
                                                                                kind: kind, payload: payload, updatedAt: Date(timeIntervalSince1970: 100)))
        }
        try await revise("unsent", .retraction)
        try await revise("photo", .retraction, actor: account)
        try await revise("trimmed", .correction, body: "never mind")
        try await revise("gained", .correction, body: "hi, example.com and example.net")
        #expect(try await store.chatLibraryCount(accountID: account, chatID: peer) == 7)
        #expect(try await listedRows(store) == 7)
        #expect(try await store.chatLibraryCount(accountID: "else@example.org", chatID: peer) == 1)
    }
}

@Test func theCountCoversEveryPartOfALongChat() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer")]) { store, url in
        // Every message shares one time, so each part ends between equal times.
        let messages = MessageStore.chatLibraryCountBatch * 2 + 10
        #expect(sqliteExecute(url: url, sql: """
            WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i < \(messages - 1))
            INSERT INTO messages(account_id,id,chat_id,sender_id,body,sent_at,outgoing)
            SELECT '\(account)','m'||i,'\(peer)','\(peer)',iif(i%5=1,'https://example.org/'||i,''),100,0 FROM n;
            WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+5 FROM n WHERE i < \(messages - 5))
            INSERT INTO attachments(account_id,message_id,name,media_type,size,hash,secret)
            SELECT '\(account)','m'||i,'p.jpg',iif(i%2=0,'image/jpeg','text/plain'),1,'',x'01' FROM n;
            """))
        #expect(try await store.chatLibraryCount(accountID: account, chatID: peer) == messages / 5 * 2)
        var parts = 0
        var older: ChatLibraryCursor?
        repeat {
            older = try await store.libraryPart(accountID: account, chatID: peer, before: older).older
            parts += 1
        } while older != nil
        #expect(parts == 3)
    }
}

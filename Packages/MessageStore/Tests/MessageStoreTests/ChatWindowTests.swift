import Foundation
import Testing
@testable import MessageStore

private let account = "me@example.org", peer = "peer@example.org", other = "other@example.org"

private func message(_ id: String, at seconds: TimeInterval, _ body: String = "Synthetic", in chat: String = peer, outgoing: Bool = false,
                     starred: Bool = false) -> StoredMessage {
    StoredMessage(id: id, accountID: account, chatID: chat, senderID: outgoing ? account : chat, body: body, sentAt: Date(timeIntervalSince1970: seconds),
                  isOutgoing: outgoing, isStarred: starred, wireID: "wire-" + id)
}

private func event(_ kind: MessageEventKind, _ target: String, by actor: String, payload: String = "{}") -> MessageEvent {
    MessageEvent(id: "\(kind.rawValue)-\(target)", chatID: peer, actorID: actor, targetWireID: "wire-" + target, kind: kind, payload: payload,
                 updatedAt: Date(timeIntervalSince1970: 9_000))
}

private func page(_ store: MessageStore, _ window: ChatWindow) async throws -> OpenChatPage {
    try await store.openChatPage(accountID: account, chatID: peer, boundary: nil) { _, _ in window }
}

// Seven messages share each second, and the other chat's lie between them.
private func fill(_ store: MessageStore, count: Int) async throws -> [String] {
    var ids: [String] = []
    for index in 0..<count {
        ids.append(String(format: "m%05d", index))
        try await store.insertMessage(message(ids[index], at: Double(index / 7)))
        if index.isMultiple(of: 3) { try await store.insertMessage(message("other-\(index)", at: Double(index / 7), in: other)) }
    }
    return ids
}

@Test func aWindowMovesBothWaysWithoutGapsOrDoubles() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer"), (other, "Other")]) { store, _ in
        let ids = try await fill(store, count: 60)
        var shown = try await page(store, .newest(limit: 10))
        #expect(shown.messages.map(\.id) == ids.suffix(10) && shown.hasOlder && !shown.hasNewer)

        // Up: ten more at the top, and at most 25 in all.
        for step in 1...5 {
            let first = try ChatLibraryCursor(#require(shown.messages.first)), last = try ChatLibraryCursor(#require(shown.messages.last))
            shown = try await page(store, .span(ChatSpan(from: first, through: last, minimum: shown.messages.count + 10, limit: 25, dropping: .newest)))
            let from = 50 - step * 10
            #expect(shown.messages.map(\.id) == Array(ids[from..<min(60, from + min(25, 10 + step * 10))]))
            #expect(shown.hasOlder == (step < 5) && shown.hasNewer == (step > 1))
        }
        // And back down to the newest.
        var steps = 0
        while shown.hasNewer {
            let first = try ChatLibraryCursor(#require(shown.messages.first)), last = try ChatLibraryCursor(#require(shown.messages.last))
            let before = try #require(ids.firstIndex(of: last.id))
            shown = try await page(store, .span(ChatSpan(from: first, through: last, newer: 10, limit: 25, dropping: .oldest)))
            let end = min(60, before + 11)
            #expect(shown.messages.map(\.id) == Array(ids[max(0, end - 25)..<end]))
            steps += 1
        }
        #expect(steps == 4 && shown.messages.last?.id == ids.last && shown.hasOlder)
    }
}

@Test func aWindowAroundAMessageFillsUpAtTheEndsOfTheChat() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer"), (other, "Other")]) { store, _ in
        let ids = try await fill(store, count: 40)
        for (target, expected) in [(20, 15..<26), (2, 0..<11), (38, 29..<40)] {
            let shown = try await page(store, .around(messageID: ids[target], older: 5, limit: 11))
            #expect(shown.messages.map(\.id) == Array(ids[expected]))
            #expect(shown.hasOlder == (expected.lowerBound > 0) && shown.hasNewer == (expected.upperBound < 40))
        }
        for elsewhere in ["other-0", "gone"] {
            await #expect(throws: MessageStoreError.invalidValue) { _ = try await page(store, .around(messageID: elsewhere, older: 5, limit: 11)) }
        }
    }
}

@Test func aWindowUpInTheChatStaysWhereItIsWhileTheChatChanges() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer"), (other, "Other")]) { store, _ in
        let ids = try await fill(store, count: 40)
        let shown = try await page(store, .around(messageID: ids[20], older: 5, limit: 11))
        let span = ChatSpan(from: ChatLibraryCursor(shown.messages[0]), through: ChatLibraryCursor(shown.messages[10]), limit: 20, dropping: .newest)
        #expect(try await store.markRead(accountID: account, chatID: peer, throughMessageID: ids[39]))
        try await store.insertMessage(message("arrived", at: 100))
        // One another device sent, arriving late.
        try await store.insertMessage(message(ids[18] + "x", at: Double(18 / 7)))
        let after = try await store.openChatPage(accountID: account, chatID: peer, boundary: "arrived") { _, _ in .span(span) }
        #expect(after.messages.map(\.id) == Array(ids[15...18]) + [ids[18] + "x"] + Array(ids[19...25]))
        #expect(after.hasNewer && after.newestReceivedID == "arrived" && after.oldest?.messageID == "arrived" && after.oldestIsAhead)
        let inside = try await store.openChatPage(accountID: account, chatID: peer, boundary: ids[17]) { _, _ in .span(span) }
        #expect(inside.oldest?.messageID == ids[17] && !inside.oldestIsAhead)
    }
}

// An archive page can store more between the window's start and the reader than a window holds.
@Test func aWindowThatOverflowsKeepsWhatIsAroundTheReader() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer"), (other, "Other")]) { store, _ in
        let ids = try await fill(store, count: 700)
        let first = try ChatLibraryCursor(#require(try await page(store, .newest(limit: 700)).messages.first))
        func shown(from: ChatLibraryCursor, through: Int?, dropping: ChatSpan.End, reader: Int) async throws -> [String] {
            let end = through.map { ChatLibraryCursor(sentAt: Date(timeIntervalSince1970: Double($0 / 7)), id: ids[$0]) }
            let reader = ChatLibraryCursor(sentAt: Date(timeIntervalSince1970: Double(reader / 7)), id: ids[reader])
            return try await page(store, .span(ChatSpan(from: from, through: end, limit: 300, dropping: dropping, reader: reader))).messages.map(\.id)
        }
        #expect(try await shown(from: first, through: nil, dropping: .newest, reader: 600) == Array(ids[400...]))
        #expect(try await shown(from: first, through: 650, dropping: .newest, reader: 250) == Array(ids[100..<400]))
        #expect(try await shown(from: first, through: 650, dropping: .newest, reader: 150) == Array(ids[..<300]), "far from what goes")
        #expect(try await shown(from: first, through: 299, dropping: .newest, reader: 290) == Array(ids[..<300]), "nothing goes")
        #expect(try await shown(from: first, through: 650, dropping: .oldest, reader: 360) == Array(ids[210..<510]))
    }
}

@Test func aSearchCoversEveryStoredMessageAsItReadsNow() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer"), (other, "Other")]) { store, _ in
        // More than one batch, with equal times across the batches' edges.
        let count = MessageStore.searchBatch + 300
        for index in 0..<count {
            try await store.insertMessage(message(String(format: "m%05d", index), at: Double(index / 7), index.isMultiple(of: 2) ? "Even one" : "Odd one"))
        }
        let words = [("first", "Crème brûlée"), ("star", "CREME, starred"), ("edited", "nothing"), ("was", "creme once"), ("unsent", "creme too")]
        for (index, (id, body)) in words.enumerated() {
            try await store.insertMessage(message(id, at: Double(index - 10), body, starred: id == "star"))
        }
        try await store.insertMessage(message("elsewhere", at: -20, "creme", in: other))
        try await store.recordEvent(accountID: account, event: event(.correction, "edited", by: peer, payload: try MessageEvent.correctionPayload("now crème")))
        let reworded = try MessageEvent.correctionPayload("something else")
        try await store.recordEvent(accountID: account, event: event(.correction, "was", by: peer, payload: reworded))
        try await store.recordEvent(accountID: account, event: event(.retraction, "unsent", by: peer))

        func found(_ term: String, starred: Bool = false) async throws -> [String] {
            let hits = try await store.searchChat(accountID: account, chatID: peer, ChatSearchQuery(term: term, starredOnly: starred)).hits
            return try await store.messages(accountID: account, chatID: peer, hits: hits[...]).map(\.id)
        }
        #expect(try await found("creme") == ["first", "star", "edited"])
        #expect(try await found("CRÈME", starred: true) == ["star"])
        #expect(try await found("", starred: true) == ["star"])
        let even = try await store.searchChat(accountID: account, chatID: peer, ChatSearchQuery(term: "even"))
        #expect(even.hits.count == count / 2)
        #expect(even.revision == store.chatRevision(accountID: account, chatID: peer))
        #expect(try await store.messages(accountID: account, chatID: peer, hits: even.hits.suffix(2)).map(\.id) == ["m01296", "m01298"])
        #expect(try await store.messages(accountID: account, chatID: other, hits: even.hits.suffix(2)).isEmpty)

        let search = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.searchChat(accountID: account, chatID: peer, ChatSearchQuery(term: "even"))
        }
        await #expect(throws: CancellationError.self) { _ = try await search.value }
    }
}

@Test func theNewestDisplayedMessageAndAnUnfinishedArchiveAreKnown() async throws {
    try await withEncryptedStore(account: account, chats: [(peer, "Peer")]) { store, _ in
        for index in 0..<6 { try await store.insertMessage(message("m\(index)", at: Double(index), outgoing: index != 4)) }
        #expect(try await store.newestDisplayed(accountID: account, chatID: peer) == nil)
        for target in ["m1", "m3"] { try await store.recordReceipt(accountID: account, event: event(.displayed, target, by: peer)) }
        #expect(try await store.newestDisplayed(accountID: account, chatID: peer)?.id == "m3")

        func whole() async throws -> Bool { try await store.holdsWholeArchive(accountID: account, archiveID: account) }
        #expect(try await whole())
        try await store.saveNewestArchivePage(accountID: account, archiveID: account, cursor: "c2", oldestID: "c1", complete: false)
        #expect(try await !whole())
        try await store.saveNewestArchivePage(accountID: account, archiveID: account, cursor: "c2", oldestID: "c1", complete: true, replacing: 1)
        try await store.recordArchiveGap(accountID: account, archiveID: account, cursor: "c0", since: nil)
        #expect(try await !whole())
    }
}

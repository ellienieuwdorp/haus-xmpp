import MessageStore
import XCTest
@testable import HausXMPP

@MainActor
final class TimelinePageCacheTests: XCTestCase {
    private func page(_ id: String = "1", firstUnread: String? = nil) -> TimelinePage {
        TimelinePage(messages: [StoredMessage(id: id, accountID: "a", chatID: "alex", senderID: "alex", body: id, sentAt: .distantPast)],
                     unread: firstUnread.map { UnreadMessages(count: 1, firstMessageID: $0, badgeCount: 1) }, revision: 1)
    }

    func testAPageIsShownOnlyWhileItIsCurrentAndReachesTheFirstUnread() {
        var cache = TimelinePageCache()
        cache.store(page(firstUnread: "1"), for: "alex", account: "a")
        cache.store(page(firstUnread: "0"), for: "maya", account: "a")
        XCTAssertNotNil(cache.page(for: "alex", account: "a", revision: 1))
        XCTAssertNil(cache.page(for: "maya", account: "a", revision: 1))
        XCTAssertNil(cache.page(for: "alex", account: "a", revision: 2))
    }

    func testPagesNeverCrossAccounts() {
        var cache = TimelinePageCache()
        cache.store(page(), for: "alex", account: "a")
        XCTAssertNil(cache.page(for: "alex", account: "b", revision: 1))
        cache.store(page(), for: "maya", account: "b")
        XCTAssertNil(cache.page(for: "alex", account: "a", revision: 1))
    }

    func testPagesOfRowsOnScreenOutlastOthers() {
        var cache = TimelinePageCache()
        cache.store(page(), for: "alex", account: "a")
        for index in 1...TimelinePageCache.capacity {
            XCTAssertTrue(cache.isCurrent("alex", account: "a", revision: 1))
            cache.store(page(), for: "\(index)", account: "a")
        }
        XCTAssertTrue(cache.isCurrent("alex", account: "a", revision: 1))
        XCTAssertFalse(cache.isCurrent("1", account: "a", revision: 1))
    }
}

final class TimelineReceiptTests: XCTestCase {
    func testADisplayedMarkerCoversEveryEarlierMessage() {
        let messages = (1...6).map { index in
            StoredMessage(id: "\(index)", accountID: "a", chatID: "alex", senderID: index == 3 ? "alex" : "a", body: "", isOutgoing: index != 3)
        }
        func event(_ kind: MessageEventKind, _ id: String) -> [MessageEvent] {
            [MessageEvent(id: "event", chatID: "alex", actorID: "alex", targetWireID: id, kind: kind, payload: "{}", updatedAt: .distantPast)]
        }
        let events = ["1": event(.delivered, "1"), "4": event(.displayed, "4"), "5": event(.delivered, "5")]
        XCTAssertEqual(TimelinePage.receipts(for: messages, events: events), ["1": .displayed, "2": .displayed, "4": .displayed, "5": .delivered])
    }
}

// A model with its own store, whose chat list rows the test shows.
@MainActor
final class TimelinePrefetchTests: XCTestCase {
    func testAChatWithItsRowOnScreenOpensWithCurrentMessages() async throws {
        let account = "synthetic@example.org", shown = "shown@example.org", hidden = "hidden@example.org", unlisted = "unlisted@example.org"
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MessageStore(url: directory.appending(path: "messages.sqlite"))
        for chat in [shown, hidden] {
            try await store.upsertChat(accountID: account, chatID: chat, title: chat)
            for index in 1...(chat == shown ? 250 : 1) {
                try await store.insertMessage(StoredMessage(id: "\(chat) \(index)", accountID: account, chatID: chat, senderID: chat, body: "\(index)",
                                                            sentAt: Date(timeIntervalSince1970: Double(index))))
            }
        }
        try await store.markRead(accountID: account, chatID: shown, throughMessageID: "\(shown) 100")
        try await store.upsertChat(accountID: account, chatID: unlisted, title: unlisted)
        let model = AppModel.synthetic(account: account)
        model.store = store
        await model.refresh()
        // Newer than the chat list.
        try await store.insertMessage(StoredMessage(id: "new", accountID: account, chatID: unlisted, senderID: unlisted, body: "new", sentAt: .now))
        for chat in [shown, hidden, unlisted] { model.chatRowAppeared(chat) }
        model.chatRowDisappeared(hidden)
        while model.prefetchingPages { await Task.yield() }

        model.prepareChat(unlisted)
        XCTAssertEqual(model.messages.last?.id, "new")
        XCTAssertEqual(model.openUnread.firstID, "new")

        model.prepareChat(hidden)
        XCTAssertNil(model.messagesLoadedFor)
        model.prepareChat(shown)
        XCTAssertEqual(model.messages.first?.id, "\(shown) 51", "the first unread message and some of what precedes it")
        let prepared = model.messages
        await model.openChat(shown)
        XCTAssertEqual(model.messages, prepared, "the load changes nothing on screen")
        model.closeChat(shown)
        while model.prefetchingPages { await Task.yield() }

        try await store.setStarred(accountID: account, messageID: "\(shown) 60", starred: true)
        model.prepareChat(shown)
        XCTAssertNil(model.messagesLoadedFor, "out of date")
        model.closeChat(shown)
        while model.prefetchingPages { await Task.yield() }
        for chat in [shown, unlisted] { model.chatRowDisappeared(chat) }
        try await store.close()
        try FileManager.default.removeItem(at: directory)
    }
}

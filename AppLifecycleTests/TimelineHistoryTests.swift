import MessageStore
import XCTest
@testable import HausXMPP

// A chat of 1,250 messages, seven to a second, over a real store and a model with no connection.
@MainActor
final class TimelineHistoryTests: XCTestCase {
    private static let account = "synthetic@example.org", chat = "peer@example.org", count = 1250
    private let ids = (0..<count).map { String(format: "m%04d", $0) }
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private lazy var model = AppModel.synthetic(account: Self.account)
    private var store: MessageStore { get throws { try XCTUnwrap(model.store) } }

    // Stored once for all tests; each has a copy.
    private static let seeded = FileManager.default.temporaryDirectory.appending(path: "timeline-history-\(UUID().uuidString).sqlite")

    override class func tearDown() {
        try? FileManager.default.removeItem(at: seeded)
        super.tearDown()
    }

    override func setUp() async throws {
        if !FileManager.default.fileExists(atPath: Self.seeded.path) {
            let store = try MessageStore(url: Self.seeded)
            for chat in [Self.chat, "other@example.org"] { try await store.upsertChat(accountID: Self.account, chatID: chat, title: chat) }
            for (index, id) in ids.enumerated() {
                try await insert(id, index == 40 ? "Crème brûlée at the café" : "Message \(index)", at: index / 7, in: store)
            }
            try await store.close()
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.seeded, to: directory.appending(path: "messages.sqlite"))
        model.store = try MessageStore(url: directory.appending(path: "messages.sqlite"))
    }

    private func open(readThrough last: String = "m1249") async throws {
        try await store.markRead(accountID: Self.account, chatID: Self.chat, throughMessageID: last)
        await model.openChat(Self.chat)
    }

    override func tearDown() async throws {
        model.closeChat(Self.chat)
        while model.prefetchingPages { await Task.yield() }
        try await store.close()
        try FileManager.default.removeItem(at: directory)
    }

    private func insert(_ id: String, _ body: String, at second: Int, isOutgoing: Bool = false, in store: MessageStore? = nil) async throws {
        try await (store ?? self.store).insertMessage(StoredMessage(
            id: id, accountID: Self.account, chatID: Self.chat, senderID: isOutgoing ? Self.account : Self.chat, body: body,
            sentAt: Date(timeIntervalSince1970: Double(second)), isOutgoing: isOutgoing, wireID: "wire-" + id))
    }

    private func record(_ kind: MessageEventKind, _ target: String, payload: String = "{}") async throws {
        try await store.recordEvent(accountID: Self.account, event: MessageEvent(
            id: "\(kind.rawValue)-\(target)", chatID: Self.chat, actorID: Self.chat, targetWireID: "wire-" + target, kind: kind, payload: payload,
            updatedAt: Date(timeIntervalSince1970: 9_000)))
    }

    private func results(_ holds: @escaping (TimelineFilter.Results) -> Bool = { _ in true }) async throws -> TimelineFilter.Results {
        await fulfillment { [model] in model.timelineFilter.results.map(holds) == true }
        return try XCTUnwrap(model.timelineFilter.results)
    }

    func testTheReaderScrollsToTheFirstMessageAndBackWithoutAGapOrADouble() async throws {
        try await open()
        XCTAssertEqual(model.messages.map(\.id), ids.suffix(100))
        let opened = model.timelineListing.id
        var most = 0
        while model.messages.first?.id != ids.first {
            let before = model.messages[0].id
            await model.loadOlderMessages()
            guard let first = ids.firstIndex(of: model.messages[0].id), ids[first] < before else { return XCTFail("nothing older after \(before)") }
            XCTAssertEqual(model.messages.map(\.id), Array(ids[first..<(first + model.messages.count)]))
            most = max(most, model.messages.count)
        }
        XCTAssertEqual(most, TimelineWindow.capacity)
        while model.timelineListing.hasNewer {
            let before = model.messages.last?.id ?? ""
            await model.loadNewerMessages()
            guard let last = ids.firstIndex(of: model.messages.last?.id ?? ""), ids[last] > before else { return XCTFail("nothing newer after \(before)") }
            XCTAssertEqual(model.messages.map(\.id), Array(ids[(last + 1 - model.messages.count)...last]))
        }
        XCTAssertEqual(model.messages.last?.id, ids.last)
        XCTAssertEqual(model.timelineListing.id, opened, "one list throughout, in which the reader keeps their place")
    }

    // A list still taking the last page in would otherwise be left without its reader's message.
    func testAListThatHasNotShownTheLastPageGetsNoOther() async throws {
        try await open()
        let shown = try XCTUnwrap(model.messages.first?.id)
        for _ in 0..<8 { await model.loadOlderMessages(before: shown) }
        XCTAssertEqual(model.messages.map(\.id), ids.suffix(200))
        await model.showMessages(around: "m0300")
        let last = try XCTUnwrap(model.messages.last?.id)
        for _ in 0..<8 { await model.loadNewerMessages(after: last) }
        XCTAssertEqual(model.messages.map(\.id), Array(ids[200..<600]))
    }

    func testAHitFarBackIsFoundCountedAndOpenedInItsPlace() async throws {
        try await open()
        model.filterTimeline(.init(term: "creme brulee"), in: Self.chat)
        let far = try await results()
        XCTAssertEqual(far.page.messages.map(\.id), ["m0040"])
        XCTAssertEqual(far.count, 1)
        XCTAssertTrue(far.isWholeHistory)
        XCTAssertEqual(model.messages.last?.id, ids.last, "the chat stays loaded behind its search")

        model.filterTimeline(.init(term: "MESSAGE"), in: Self.chat)
        let many = try await results { $0.query.term == "MESSAGE" }
        XCTAssertEqual(many.count, Self.count - 1)
        XCTAssertEqual(many.page.messages.map(\.id), ids.suffix(100))
        await model.loadOlderMessages(ofResults: true)
        XCTAssertEqual(model.timelineFilter.results?.page.messages.map(\.id), ids.suffix(200))

        let found = await TimelineMessageSearch(history: model, chatID: Self.chat, clock: SkippingClock()).load(.listed("m0040"))
        XCTAssertEqual(found, "m0040")
        XCTAssertEqual(model.timelineListing.place, .message("m0040"))
        XCTAssertEqual(model.messages.map(\.id), Array(ids[0..<200]))
        await model.showNewestMessages()
        XCTAssertEqual(model.messages.map(\.id), ids.suffix(100))
        XCTAssertFalse(model.timelineListing.hasNewer)
    }

    // What the reader sees stays while the chat changes in and after the window, and nothing old counts as read.
    func testTheChatChangesWhileTheReaderIsFarUp() async throws {
        try await open()
        model.filterTimeline(.init(term: "message"), in: Self.chat)
        _ = try await results()
        await model.showMessages(around: "m0300")
        let listing = model.timelineListing, shown = model.messages.map(\.id)
        XCTAssertEqual(shown, Array(ids[200..<400]))

        try await insert("arrived", "A new message", at: 5000)
        try await record(.correction, "m0310", payload: try MessageEvent.correctionPayload("Reworded"))
        try await record(.retraction, "m0290")
        try await record(.retraction, "m1000")
        await model.refresh()
        XCTAssertEqual(model.messages.map(\.id), shown)
        XCTAssertEqual(model.timelineListing, listing)
        XCTAssertEqual(model.messages.first { $0.id == "m0310" }?.body, "Reworded")
        XCTAssertEqual(model.messages.first { $0.id == "m0290" }?.isRetracted, true)
        XCTAssertEqual(model.openUnread.count, 1)
        let found = try await results { $0.count != Self.count - 1 }
        XCTAssertEqual(found.count, Self.count - 1 + 1 - 3, "the arrival, without what no longer says it")
        XCTAssertEqual(found.page.messages.last?.id, "arrived")

        let old = try XCTUnwrap(model.messages.last)
        let moved = await model.recordRead(ReadMarks.Seen(old, in: model.messages))
        XCTAssertFalse(moved)
        XCTAssertEqual(model.openUnread.count, 1)
        let isPast = try await store.isReadPast(accountID: Self.account, chatID: Self.chat, messageID: old.id)
        XCTAssertTrue(isPast, "no marker goes out for it")
    }

    func testAnotherChatEndsTheSearchAndTheLoad() async throws {
        try await open()
        let model = model
        model.filterTimeline(.init(term: "message"), in: Self.chat)
        let load = Task { await model.showMessages(around: "m0300") }
        await Task.yield()
        await model.openChat("other@example.org")
        await load.value
        for _ in 0..<200 { await Task.yield() }
        XCTAssertNil(model.timelineFilter.results)
        XCTAssertEqual(model.messages, [])
        XCTAssertEqual(model.messagesLoadedFor, "other@example.org")
        XCTAssertNil(model.error)
        model.closeChat("other@example.org")
    }

    // 650 unread messages, more than the window holds: the chat opens at the first, with the newest far outside.
    func testGoingToTheNewestStopsAtUnreadAheadWhileAPageLoads() async throws {
        try await open(readThrough: "m0599")
        XCTAssertEqual(model.messages.first?.id, "m0550")
        await model.showMessages(around: "m0300")
        let page = Task { await model.loadOlderMessages() }
        await Task.yield()
        XCTAssertEqual(model.timelineWindow.step, .older)
        await model.showNewestMessages()
        _ = await page.value
        XCTAssertEqual(model.timelineListing.place, .message("m0600"))
        XCTAssertEqual(model.openUnread.firstID, "m0600")
        // Asked for again while on its way there, it is the newest.
        await model.showMessages(around: "m0300")
        let first = Task { await model.showNewestMessages() }
        await Task.yield()
        await model.showNewestMessages()
        await first.value
        XCTAssertEqual(model.messages.last?.id, ids.last)
    }

    func testAJumpPastUnreadMessagesStaysThroughTheNextLoadAndReadsNone() async throws {
        try await open(readThrough: "m0599")
        model.openUnread.jump()
        await model.showMessages(around: "m1240")
        model.openUnread.landed()
        let listing = model.timelineListing, shown = model.messages.map(\.id)
        XCTAssertTrue(shown.contains("m1240"))
        await model.refresh()
        XCTAssertEqual(model.messages.map(\.id), shown)
        XCTAssertEqual(model.timelineListing, listing)
        XCTAssertFalse(model.openUnread.reads { id in !shown.contains(id) }, "the unread messages it passed")
        XCTAssertEqual(model.openUnread.count, 650)
    }

    func testAMessageSentFromFarUpStaysOnScreenThroughTheNextLoad() async throws {
        try await open(readThrough: "m0599")
        await model.showMessages(around: "m0300")
        try await insert("sent", "On my way", at: 5000, isOutgoing: true)
        model.ownMessageStored(in: Self.chat, account: Self.account)
        await model.refresh()
        XCTAssertEqual(model.messages.last?.id, "sent")
        let listing = model.timelineListing
        await model.refresh()
        XCTAssertEqual(model.messages.last?.id, "sent")
        XCTAssertEqual(model.timelineListing, listing)
        XCTAssertEqual(model.openUnread.count, 650, "a load marks nothing read")
    }

    // An archive page fills a gap between the start of the window and what the reader sees.
    func testMessagesStoredAboveTheReaderNeverPushTheirRowOut() async throws {
        try await open()
        for _ in 0..<2 { await model.loadOlderMessages() }
        model.timelineFollowsNewest(false)
        model.timelineWindow.reader = { "m1200" }
        let listing = model.timelineListing
        for index in 0..<300 { try await insert(String(format: "late%03d", index), "Late \(index)", at: 150) }
        await model.refresh()
        let row = try XCTUnwrap(model.messages.firstIndex { $0.id == "m1200" })
        XCTAssertLessThanOrEqual(model.messages.count, TimelineWindow.capacity)
        XCTAssertEqual(model.messages[row...].map(\.id), Array(ids[1200...]))
        XCTAssertEqual(model.timelineListing, listing)
    }

    func testTheNewestResultIsShownThoughAPageOfThemLoads() async throws {
        try await open()
        model.filterTimeline(.init(term: "message"), in: Self.chat)
        _ = try await results()
        let page = Task { await model.loadOlderMessages(ofResults: true) }
        await Task.yield()
        let before = model.timelineFilter.results?.listing.id
        await model.showNewestMessages(ofResults: true)
        _ = await page.value
        XCTAssertNotEqual(model.timelineFilter.results?.listing.id, before)
        XCTAssertEqual(model.timelineFilter.results?.page.messages.map(\.id), ids.suffix(100))
    }
}

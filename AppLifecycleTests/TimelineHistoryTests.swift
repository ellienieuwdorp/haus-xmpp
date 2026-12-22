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

    override func setUp() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        model.store = try MessageStore(url: directory.appending(path: "messages.sqlite"))
        for chat in [Self.chat, "other@example.org"] { try await store.upsertChat(accountID: Self.account, chatID: chat, title: chat) }
        for (index, id) in ids.enumerated() {
            try await insert(id, index == 40 ? "Crème brûlée at the café" : "Message \(index)", at: index / 7)
        }
        try await store.markRead(accountID: Self.account, chatID: Self.chat, throughMessageID: XCTUnwrap(ids.last))
        await model.openChat(Self.chat)
    }

    override func tearDown() async throws {
        model.closeChat(Self.chat)
        while model.prefetchingPages { await Task.yield() }
        try await store.close()
        try FileManager.default.removeItem(at: directory)
    }

    private func insert(_ id: String, _ body: String, at second: Int) async throws {
        try await store.insertMessage(StoredMessage(id: id, accountID: Self.account, chatID: Self.chat, senderID: Self.chat, body: body,
                                                    sentAt: Date(timeIntervalSince1970: Double(second)), wireID: "wire-" + id))
    }

    private func record(_ kind: MessageEventKind, _ target: String, payload: String = "{}") async throws {
        try await store.recordEvent(accountID: Self.account, event: MessageEvent(
            id: "\(kind.rawValue)-\(target)", chatID: Self.chat, actorID: Self.chat, targetWireID: "wire-" + target, kind: kind, payload: payload,
            updatedAt: Date(timeIntervalSince1970: 9_000)))
    }

    private func results(_ holds: (TimelineFilter.Results) -> Bool = { _ in true }) async -> TimelineFilter.Results {
        while true {
            if let results = model.timelineFilter.results, holds(results) { return results }
            await Task.yield()
        }
    }

    func testTheReaderScrollsToTheFirstMessageAndBackWithoutAGapOrADouble() async {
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
        let shown = try XCTUnwrap(model.messages.first?.id)
        for _ in 0..<8 { await model.loadOlderMessages(before: shown) }
        XCTAssertEqual(model.messages.map(\.id), ids.suffix(200))
        await model.showMessages(around: "m0300")
        let last = try XCTUnwrap(model.messages.last?.id)
        for _ in 0..<8 { await model.loadNewerMessages(after: last) }
        XCTAssertEqual(model.messages.map(\.id), Array(ids[200..<600]))
    }

    func testAHitFarBackIsFoundCountedAndOpenedInItsPlace() async {
        model.filterTimeline(.init(term: "creme brulee"), in: Self.chat)
        let far = await results()
        XCTAssertEqual(far.page.messages.map(\.id), ["m0040"])
        XCTAssertEqual(far.count, 1)
        XCTAssertTrue(far.isWholeHistory)
        XCTAssertEqual(model.messages.last?.id, ids.last, "the chat stays loaded behind its search")

        model.filterTimeline(.init(term: "MESSAGE"), in: Self.chat)
        let many = await results { $0.query.term == "MESSAGE" }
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
        model.filterTimeline(.init(term: "message"), in: Self.chat)
        _ = await results()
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
        let found = await results { $0.count != Self.count - 1 }
        XCTAssertEqual(found.count, Self.count - 1 + 1 - 3, "the arrival, without what no longer says it")
        XCTAssertEqual(found.page.messages.last?.id, "arrived")

        let old = try XCTUnwrap(model.messages.last)
        let moved = await model.recordRead(ReadMarks.Seen(old, in: model.messages))
        XCTAssertFalse(moved)
        XCTAssertEqual(model.openUnread.count, 1)
        let isPast = try await store.isReadPast(accountID: Self.account, chatID: Self.chat, messageID: old.id)
        XCTAssertTrue(isPast, "no marker goes out for it")
    }

    func testAnotherChatEndsTheSearchAndTheLoad() async {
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
}

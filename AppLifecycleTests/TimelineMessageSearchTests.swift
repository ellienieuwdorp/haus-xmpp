import XCTest
@testable import HausXMPP

@MainActor
final class TimelineMessageSearchTests: XCTestCase {
    private static let chat = "alex@example.org"

    // Each sleep moves time straight to its deadline, so a search that waits seconds runs at once.
    private final class SkippingClock: Clock, @unchecked Sendable {
        struct Instant: InstantProtocol {
            var offset: Duration
            func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
            func duration(to other: Instant) -> Duration { other.offset - offset }
            static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
        }

        private let lock = NSLock()
        private var current = Instant(offset: .zero)
        var now: Instant { lock.withLock { current } }
        var minimumResolution: Duration { .zero }

        func sleep(until deadline: Instant, tolerance: Duration?) async throws {
            try Task.checkCancellation()
            lock.withLock { current = max(current, deadline) }
            await Task.yield()
        }
    }

    // Pages arrive oldest last: each load prepends the next one, at once or, as an archive backfill, `backfill` later.
    private final class History: TimelineHistory {
        let clock = SkippingClock()
        var accountID = "me@example.org"
        var messagesLoadedFor: String? = TimelineMessageSearchTests.chat
        var loaded: [String] = ["a", "b"]
        var pages: [[String]] = []
        var mayBringMore = true
        var backfill: Duration?
        var loads = 0
        var onLoad: () -> Void = {}
        private var landing: (page: [String], at: SkippingClock.Instant)?

        var oldestLoadedMessageID: String? { land(); return loaded.first }
        func hasLoaded(_ messageID: String) -> Bool { land(); return loaded.contains(messageID) }
        func isBackfilling(chat: String) -> Bool { land(); return landing != nil }
        func quotedMessageID(_ reference: String, in chatID: String) -> String? { nil }

        func loadOlderMessages(all: Bool) -> Bool {
            loads += 1
            onLoad()
            guard !pages.isEmpty else { return mayBringMore }
            let page = pages.removeFirst()
            if let backfill { landing = (page, clock.now.advanced(by: backfill)) } else { loaded = page + loaded }
            return mayBringMore
        }

        private func land() {
            guard let landing, clock.now >= landing.at else { return }
            loaded = landing.page + loaded
            self.landing = nil
        }
    }

    private let history = History()

    // The timeline shows what the history held when it last settled.
    private func find(_ target: String?, resolve: (() -> String?)? = nil) async -> String? {
        var shown = Set(history.loaded)
        let search = TimelineMessageSearch(history: history, chatID: Self.chat, clock: history.clock)
        return await search.find(resolve: { resolve?() ?? target }, isShown: { shown.contains($0) },
                                 settle: { [history] _ in shown = Set(history.loaded) })
    }

    func testALoadedMessageIsFoundWithoutPaging() async {
        let found = await find("b")
        XCTAssertEqual(found, "b")
        XCTAssertEqual(history.loads, 0)
    }

    func testWindowRaisesPageTheMessageIn() async {
        history.pages = [["x", "y"], ["t", "u"], ["older"]]
        let found = await find("t")
        XCTAssertEqual(found, "t")
        XCTAssertEqual(history.loads, 2, "stops at the page that holds it")
    }

    func testARunningBackfillIsWaitedForPastTheRoundsDeadline() async {
        history.pages = [["t"]]
        history.backfill = .milliseconds(2500)
        let found = await find("t")
        XCTAssertEqual(found, "t")
        XCTAssertEqual(history.loads, 1, "one round, extended while the archive pages in")
        XCTAssertGreaterThanOrEqual(history.clock.now.offset, .milliseconds(2500))
    }

    func testEmptyRoundsEndTheSearch() async {
        let found = await find("never")
        XCTAssertNil(found)
        XCTAssertEqual(history.loads, 3, "three empty rounds in a row")
        XCTAssertEqual(history.clock.now.offset, .seconds(3), "each waits out its deadline")

        let exhausted = History()
        exhausted.mayBringMore = false
        let search = TimelineMessageSearch(history: exhausted, chatID: Self.chat, clock: exhausted.clock)
        let none = await search.find(resolve: { "never" }, isShown: { _ in false }, settle: { _ in })
        XCTAssertNil(none)
        XCTAssertEqual(exhausted.loads, 1, "nothing more can come")
    }

    func testTheSearchIsBoundedByItsRounds() async {
        history.pages = (0..<100).map { ["p\($0)"] }
        let found = await find("never")
        XCTAssertNil(found)
        XCTAssertEqual(history.loads, 40)
    }

    func testAQuoteNotStoredYetIsResolvedAgainAfterEachPage() async {
        history.pages = [["p"], ["t"]]
        let found = await find(nil) { [history] in history.loaded.contains("t") ? "t" : nil }
        XCTAssertEqual(found, "t")
        XCTAssertEqual(history.loads, 2)
    }

    func testTheSearchEndsWhenTheChatOrAccountChanges() async {
        history.pages = [["x"], ["t"]]
        history.onLoad = { [history] in history.messagesLoadedFor = "maya@example.org" }
        let afterChat = await find("t")
        XCTAssertNil(afterChat)
        XCTAssertEqual(history.loads, 1)

        let switched = History()
        switched.pages = [["t"]]
        switched.onLoad = { [switched] in switched.accountID = "other@example.org" }
        let search = TimelineMessageSearch(history: switched, chatID: Self.chat, clock: switched.clock)
        let afterAccount = await search.find(resolve: { "t" }, isShown: { [switched] in switched.hasLoaded($0) }, settle: { _ in })
        XCTAssertNil(afterAccount)
    }
}

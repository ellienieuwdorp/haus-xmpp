import XCTest
@testable import HausXMPP

// Each sleep moves time straight to its deadline, so what waits seconds runs at once.
final class SkippingClock: Clock, @unchecked Sendable {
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

@MainActor
final class TimelineMessageSearchTests: XCTestCase {
    private static let chat = "alex@example.org"

    // `a` and `b` are loaded and `stored` is further back; the archive brings `pages` in, at once or `backfill` later.
    private final class History: TimelineHistory {
        let clock = SkippingClock()
        let openUnread = OpenChatUnread()
        var accountID = "me@example.org"
        var messagesLoadedFor: String? = TimelineMessageSearchTests.chat
        var loaded: Set<String> = ["a", "b"]
        var stored: Set<String> = []
        var pages: [String] = []
        var mayBringMore = true
        var backfill: Duration?
        var requests = 0, missing = 0
        var shownAround: [String] = []
        var onAsk: () -> Void = {}
        private var revision = 0
        private var landing: (page: String, at: SkippingClock.Instant)?

        var oldestLoadedMessageID: String? { "a" }
        var openChatRevision: Int { land(); return revision }
        func hasLoaded(_ messageID: String) -> Bool { loaded.contains(messageID) }
        func isBackfilling(chat: String) -> Bool { land(); return landing != nil }
        func quotedMessageID(_ reference: String, in chatID: String) -> String? {
            loaded.union(stored).contains(reference) ? reference : nil
        }
        func timelineFollowsNewest(_ follows: Bool) {}
        func messageIsMissing() { missing += 1 }

        func showMessages(around messageID: String) {
            shownAround.append(messageID)
            onAsk()
            if stored.contains(messageID) { loaded = [messageID] }
        }

        func requestEarlierHistory() -> Bool {
            requests += 1
            onAsk()
            guard !pages.isEmpty else { return mayBringMore }
            landing = (pages.removeFirst(), clock.now.advanced(by: backfill ?? .zero))
            return mayBringMore
        }

        private func land() {
            guard let landing, clock.now >= landing.at else { return }
            stored.insert(landing.page)
            revision += 1
            self.landing = nil
        }
    }

    private let history = History()

    private func load(_ target: TimelineJumpTarget, in history: History? = nil) async -> String? {
        let history = history ?? self.history
        return await TimelineMessageSearch(history: history, chatID: Self.chat, clock: history.clock).load(target)
    }

    func testAMessageFarBackIsLoadedWithWhatSurroundsItAndALoadedOneStays() async {
        history.stored = ["old"]
        let loaded = await load(.listed("b")), old = await load(.listed("old"))
        XCTAssertEqual([loaded, old], ["b", "old"])
        XCTAssertEqual(history.shownAround, ["old"])
        XCTAssertEqual(history.requests, 0, "the server is not asked for a stored message")
    }

    func testAQuoteNotStoredYetWaitsForTheArchive() async {
        history.pages = ["p", "t"]
        history.backfill = .milliseconds(2500)
        let found = await load(.quoted("t"))
        XCTAssertEqual(found, "t")
        XCTAssertEqual(history.requests, 2, "resolved again after each page")
        XCTAssertGreaterThanOrEqual(history.clock.now.offset, .seconds(5), "past the deadline of a round while pages come in")
    }

    func testAnArchiveThatBringsNothingEndsTheWait() async {
        let none = await load(.quoted("never"))
        XCTAssertNil(none)
        XCTAssertEqual(history.requests, 3, "three empty rounds in a row")
        XCTAssertEqual(history.clock.now.offset, .seconds(3), "each waits out its deadline")
        XCTAssertEqual(history.missing, 1)

        let exhausted = History(), endless = History()
        exhausted.mayBringMore = false
        endless.pages = (0..<100).map { "p\($0)" }
        let nothing = [await load(.quoted("never"), in: exhausted), await load(.quoted("never"), in: endless)]
        XCTAssertEqual(nothing, [nil, nil])
        XCTAssertEqual([exhausted.requests, endless.requests], [1, 40])
    }

    func testARemovedMessageIsNotAskedOfTheArchive() async {
        let found = await load(.listed("gone"))
        XCTAssertNil(found)
        XCTAssertEqual([history.requests, history.missing], [0, 1])
    }

    func testAnotherChatOrAccountEndsItWithoutAWord() async {
        history.stored = ["t"]
        history.onAsk = { [history] in history.messagesLoadedFor = "maya@example.org" }
        let switched = History()
        switched.pages = ["t"]
        switched.onAsk = { [switched] in switched.accountID = "other@example.org" }
        let found = [await load(.listed("t")), await load(.quoted("t"), in: switched)]
        XCTAssertEqual(found, [nil, nil])
        XCTAssertEqual(history.missing + switched.missing, 0, "the reader left")
    }
}

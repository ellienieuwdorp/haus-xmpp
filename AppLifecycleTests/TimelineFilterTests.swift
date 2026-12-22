import MessageStore
import XCTest
@testable import HausXMPP

// Search in the open chat over a history that answers when the test says so.
@MainActor
final class TimelineFilterTests: XCTestCase {
    private static let scope = TimelineFilter.Scope(account: "me@example.org", chatID: "alex@example.org")

    private final class Source: TimelineFilterSource {
        // Searches that are waiting for their answer, by term.
        var waiting: [String: CheckedContinuation<ChatSearchHits, any Error>] = [:]
        var failures = 0
        var searches = 0, isWhole = true

        func search(_ query: ChatSearchQuery, in scope: TimelineFilter.Scope) async throws -> ChatSearchHits {
            try await withCheckedThrowingContinuation {
                searches += 1
                waiting[query.term] = $0
            }
        }

        func page(of hits: ArraySlice<ChatSearchHits.Hit>, in scope: TimelineFilter.Scope) -> TimelinePage { TimelinePage(messages: []) }
        func holdsWholeHistory(of scope: TimelineFilter.Scope) -> Bool { isWhole }
        func searchFailed(_ error: any Error) { failures += 1 }

        func answer(_ term: String, with result: Result<ChatSearchHits, any Error> = .success(.init(hits: [], revision: 1))) {
            waiting.removeValue(forKey: term)?.resume(with: result)
        }
    }

    private let source = Source()

    private func asked(for term: String) async { await fulfillment { [source] in source.waiting[term] != nil } }

    private func shown(by filter: TimelineFilter, _ holds: @escaping (TimelineFilter) -> Bool) async {
        await fulfillment { holds(filter) }
    }

    func testTypingOnReplacesTheSearchAndASlowOneSaysSo() async {
        let filter = TimelineFilter(clock: SkippingClock())
        filter.source = source
        filter.show(.init(term: "sta"), in: Self.scope)
        await asked(for: "sta")
        await shown(by: filter) { $0.isSlow }
        filter.show(.init(term: "station"), in: Self.scope)
        XCTAssertFalse(filter.isSlow, "counted from the new search")
        await asked(for: "station")
        source.answer("station")
        await shown(by: filter) { $0.results != nil }
        source.answer("sta")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(filter.results?.query.term, "station")
        XCTAssertFalse(filter.isSlow)
    }

    // The store throws while it is parked in the background.
    func testASearchThatFailedRunsAgainWithTheChatsNextLoadAndAClosedOneIsOver() async {
        let filter = TimelineFilter(clock: SkippingClock())
        filter.source = source
        filter.show(.init(term: "station"), in: Self.scope)
        await asked(for: "station")
        source.answer("station", with: .failure(MessageStoreError.suspended))
        await shown(by: filter) { [source] _ in source.failures == 1 }
        filter.chatChanged(to: 1)
        await asked(for: "station")
        source.answer("station")
        await shown(by: filter) { $0.results != nil }

        filter.show(.init(term: "harbour"), in: Self.scope)
        await asked(for: "harbour")
        filter.close()
        XCTAssertNil(filter.results)
        source.answer("harbour")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(filter.results)
        XCTAssertEqual(source.failures, 1)
    }

    // The search read the chat as it was before the change, and one runs at a time, so the older never ends last.
    func testAChangeDuringTheSearchIsSearchedForAsItEnds() async {
        let filter = TimelineFilter(clock: SkippingClock())
        filter.source = source
        for (term, change) in [("station", 2), ("harbour", 4)] {
            source.isWhole = true
            filter.show(.init(term: term), in: Self.scope)
            await asked(for: term)
            filter.chatChanged(to: change)
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(source.searches, change - 1)
            source.answer(term, with: .success(.init(hits: [], revision: change - 1)))
            await shown(by: filter) { [source] in $0.results?.query.term == term && source.searches == change }
            source.isWhole = false
            source.answer(term, with: .success(.init(hits: [], revision: change)))
            await shown(by: filter) { $0.results?.isWholeHistory == false }
        }
        filter.chatChanged(to: 4)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(source.searches, 4, "nothing new to find")
    }
}

extension XCTestCase {
    // Ends the test's wait, not only its patience: `holds` is asked again in each turn of the main actor until the deadline.
    @MainActor func fulfillment(within limit: TimeInterval = 10, of holds: @escaping @MainActor () -> Bool) async {
        let reached = expectation(description: "reached")
        let asking = Task {
            while !holds() {
                if Task.isCancelled { return }
                await Task.yield()
            }
            reached.fulfill()
        }
        await fulfillment(of: [reached], timeout: limit)
        asking.cancel()
    }
}

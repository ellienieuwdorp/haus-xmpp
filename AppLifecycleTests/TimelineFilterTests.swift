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
        var asked: AsyncStream<String>.Iterator
        private let asks: AsyncStream<String>.Continuation
        var failures = 0

        init() {
            let (stream, asks) = AsyncStream.makeStream(of: String.self)
            (asked, self.asks) = (stream.makeAsyncIterator(), asks)
        }

        func search(_ query: ChatSearchQuery, in scope: TimelineFilter.Scope) async throws -> ChatSearchHits {
            try await withCheckedThrowingContinuation {
                waiting[query.term] = $0
                asks.yield(query.term)
            }
        }

        func page(of hits: ArraySlice<ChatSearchHits.Hit>, in scope: TimelineFilter.Scope) -> TimelinePage { TimelinePage(messages: []) }
        func holdsWholeHistory(of scope: TimelineFilter.Scope) -> Bool { true }
        func searchFailed(_ error: any Error) { failures += 1 }

        func nextSearch() async -> String? {
            var asked = asked
            defer { self.asked = asked }
            return await asked.next(isolation: MainActor.shared)
        }

        func answer(_ term: String, with result: Result<ChatSearchHits, any Error> = .success(.init(hits: [], revision: 1))) {
            waiting.removeValue(forKey: term)?.resume(with: result)
        }
    }

    private let source = Source()

    private func shown(by filter: TimelineFilter, _ holds: @escaping (TimelineFilter) -> Bool) async {
        while !holds(filter) { await Task.yield() }
    }

    func testTypingOnReplacesTheSearchAndASlowOneSaysSo() async {
        let filter = TimelineFilter(clock: SkippingClock())
        filter.source = source
        filter.show(.init(term: "sta"), in: Self.scope)
        let first = await source.nextSearch()
        await shown(by: filter) { $0.isSlow }
        filter.show(.init(term: "station"), in: Self.scope)
        let second = await source.nextSearch()
        XCTAssertEqual([first, second], ["sta", "station"])
        XCTAssertFalse(filter.isSlow, "counted from the new search")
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
        _ = await source.nextSearch()
        source.answer("station", with: .failure(MessageStoreError.suspended))
        await shown(by: filter) { [source] _ in source.failures == 1 }
        filter.chatChanged(to: 1)
        _ = await source.nextSearch()
        source.answer("station")
        await shown(by: filter) { $0.results != nil }

        filter.show(.init(term: "harbour"), in: Self.scope)
        _ = await source.nextSearch()
        filter.close()
        XCTAssertNil(filter.results)
        source.answer("harbour")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(filter.results)
        XCTAssertEqual(source.failures, 1)
    }
}

import Foundation
import MessageStore
import Observation

@MainActor protocol TimelineFilterSource: AnyObject {
    // Each throws `CancellationError` once another account or chat is open.
    func search(_ query: ChatSearchQuery, in scope: TimelineFilter.Scope) async throws -> ChatSearchHits
    func page(of hits: ArraySlice<ChatSearchHits.Hit>, in scope: TimelineFilter.Scope) async throws -> TimelinePage
    func holdsWholeHistory(of scope: TimelineFilter.Scope) async throws -> Bool
    func searchFailed(_ error: any Error)
}

// Search in the open chat and its starred filter. Every stored message is searched; of the matches only a page is
// loaded, which moves through them as the chat's window does.
@MainActor @Observable final class TimelineFilter {
    struct Scope: Equatable, Sendable {
        let account: String, chatID: String
    }

    struct Results {
        let query: ChatSearchQuery
        fileprivate(set) var page: TimelinePage
        fileprivate(set) var count: Int
        fileprivate(set) var listing: TimelineListing
        // False when the server is known to have messages of this chat that this device does not.
        fileprivate(set) var isWholeHistory: Bool
    }

    static let slowAfter: Duration = .milliseconds(300)

    // The last search that finished, shown until the next one has.
    private(set) var results: Results?
    private(set) var isSlow = false
    @ObservationIgnored weak var source: (any TimelineFilterSource)?
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private var query = ChatSearchQuery()
    @ObservationIgnored private var scope: Scope?
    @ObservationIgnored private var hits = ChatSearchHits(hits: [], revision: 0)
    // Of `hits`, what `results` holds.
    @ObservationIgnored private var range = 0..<0
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private var search: Task<Void, Never>?
    @ObservationIgnored private var slow: Task<Void, Never>?
    @ObservationIgnored private var refresh: Task<Void, Never>?
    @ObservationIgnored private var isStale = false
    // The newest state of the chat a load told of, which every search ends up covering.
    @ObservationIgnored private var revision = 0
    // The chat's next load searches again.
    @ObservationIgnored private var hasFailed = false
    // Counts moves through the matches, and up as a search starts or closes, so an earlier move does nothing more.
    @ObservationIgnored private var moves = 0
    @ObservationIgnored private var isMoving = false

    init(clock: any Clock<Duration> = ContinuousClock()) { self.clock = clock }

    func show(_ query: ChatSearchQuery, in scope: Scope) {
        guard query != self.query || scope != self.scope else { return }
        stop()
        if scope != self.scope { results = nil }
        (self.query, self.scope) = (query, scope)
        guard !query.isEmpty else { return close() }
        start(query, in: scope)
    }

    private func start(_ query: ChatSearchQuery, in scope: Scope) {
        hasFailed = false
        search = Task { [weak self] in await self?.find(query, in: scope) }
        slow = Task { [weak self, clock] in
            do { try await clock.sleep(for: Self.slowAfter) } catch { return }
            if !Task.isCancelled { self?.isSlow = true }
        }
    }

    func close() {
        stop()
        (query, scope, hits, range) = (ChatSearchQuery(), nil, ChatSearchHits(hits: [], revision: 0), 0..<0)
        if results != nil { results = nil }
    }

    private func stop() {
        search?.cancel()
        refresh?.cancel()
        slow?.cancel()
        moves += 1
        (search, refresh, slow, isStale, isMoving, hasFailed, revision) = (nil, nil, nil, false, false, false, 0)
        if isSlow { isSlow = false }
    }

    private func find(_ query: ChatSearchQuery, in scope: Scope) async {
        guard let source else { return }
        do {
            let found = try await source.search(query, in: scope)
            let newest = max(0, found.hits.count - TimelineWindow.page)..<found.hits.count
            let page = try await source.page(of: found.hits[newest], in: scope)
            let isWhole = try await source.holdsWholeHistory(of: scope)
            try Task.checkCancellation()
            slow?.cancel()
            isSlow = false
            serial += 1
            (hits, range) = (found, newest)
            results = Results(query: query, page: page, count: found.hits.count,
                              listing: TimelineListing(id: .init(isResults: true, serial: serial), place: .newest), isWholeHistory: isWhole)
            search = nil
            chatChanged(to: revision)
        } catch {
            guard !Task.isCancelled else { return }
            search = nil
            slow?.cancel()
            isSlow = false
            guard !(error is CancellationError) else { return }
            hasFailed = true
            source.searchFailed(error)
        }
    }

    // What is listed is read again at once, for an edit or a star to show; then the chat is searched again. A search still
    // running does so as it ends.
    func chatChanged(to latest: Int) {
        guard let scope else { return }
        revision = max(revision, latest)
        if hasFailed { return start(query, in: scope) }
        guard search == nil, results != nil, hits.revision < revision else { return }
        isStale = true
        guard refresh == nil else { return }
        let query = query
        refresh = Task { [weak self] in
            while let self, isStale, !Task.isCancelled {
                isStale = false
                do { try await update(query, in: scope) } catch { break }
            }
            if !Task.isCancelled { self?.refresh = nil }
        }
    }

    private func update(_ query: ChatSearchQuery, in scope: Scope) async throws {
        guard let source else { return }
        try await load(range, in: scope)
        let found = try await source.search(query, in: scope)
        let shown = range, next = Self.range(of: hits.hits[shown], endsWithNewest: shown.upperBound == hits.hits.count, in: found.hits)
        let page = try await source.page(of: found.hits[next], in: scope)
        let isWhole = try await source.holdsWholeHistory(of: scope)
        try Task.checkCancellation()
        // The reader moved on through the matches meanwhile.
        guard range == shown else { return isStale = true }
        (hits, range) = (found, next)
        results?.page = page
        results?.count = found.hits.count
        results?.listing.hasNewer = next.upperBound < found.hits.count
        results?.isWholeHistory = isWhole
    }

    // The same matches in a newer search, and after them the newer ones when the last match was among them.
    private static func range(of listed: ArraySlice<ChatSearchHits.Hit>, endsWithNewest: Bool, in found: [ChatSearchHits.Hit]) -> Range<Int> {
        let listed = Set(listed)
        let last = endsWithNewest ? found.count : found.lastIndex(where: listed.contains).map { $0 + 1 } ?? found.count
        let first = min(found.firstIndex(where: listed.contains) ?? last, max(0, last - TimelineWindow.page))
        return first..<min(last, first + TimelineWindow.capacity)
    }

    func loadOlder() async -> Bool {
        guard range.lowerBound > 0 else { return false }
        let first = max(0, range.lowerBound - TimelineWindow.page)
        _ = await move(to: first..<min(range.upperBound, first + TimelineWindow.capacity))
        return true
    }

    func loadNewer() async {
        guard range.upperBound < hits.hits.count else { return }
        let last = min(hits.hits.count, range.upperBound + TimelineWindow.newerPage)
        _ = await move(to: max(range.lowerBound, last - TimelineWindow.capacity)..<last)
    }

    // The reader asked for it, so it takes over from a page still loading, and starts over when the matches change under it.
    func showNewest() async {
        var isDone = false
        while !isDone {
            let count = hits.hits.count
            isDone = await move(to: max(0, count - TimelineWindow.page)..<count, place: .newest)
        }
    }

    // False when the matches it was for are no longer the ones listed.
    private func move(to next: Range<Int>, place: TimelineListing.Place? = nil) async -> Bool {
        guard place != nil || !isMoving, let scope else { return true }
        moves += 1
        let started = moves
        isMoving = true
        defer { if moves == started { isMoving = false } }
        // A page that fails is asked for again at the next scroll.
        do { return try await load(next, in: scope, place: place) || moves != started } catch { return true }
    }

    @discardableResult
    private func load(_ next: Range<Int>, in scope: Scope, place: TimelineListing.Place? = nil) async throws -> Bool {
        guard let source else { return true }
        let asked = (hits: hits, query: query, range: range, move: moves)
        let page = try await source.page(of: asked.hits.hits[next], in: scope)
        try Task.checkCancellation()
        guard asked.query == query, asked.hits == hits, asked.range == range, asked.move == moves, scope == self.scope else { return false }
        range = next
        results?.page = page
        results?.listing.hasNewer = next.upperBound < hits.hits.count
        guard let place else { return true }
        serial += 1
        results?.listing.id.serial = serial
        results?.listing.place = place
        return true
    }
}

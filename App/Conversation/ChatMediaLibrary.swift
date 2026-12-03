import Foundation
import MessageStore
import Observation

@MainActor
protocol ChatLibrarySource: AnyObject {
    var accountID: String { get }
    func chatLibraryPage(accountID: String, chatID: String, kind: ChatLibraryKind, window: ChatLibraryWindow, limit: Int) async throws -> ChatLibraryPage
}

// One message of a chat's library, with retractions and corrections applied.
struct ChatLibraryItem: Identifiable, Equatable, Sendable {
    let message: StoredMessage
    // Web links in the body, in order and without repeats: the store's rule for the links kind.
    let links: [URL]

    init(_ message: StoredMessage) {
        self.message = message
        links = LinkScan.previewableURLs(in: message.body, uploadHosts: [])
    }

    var id: String { message.id }
    var sentAt: Date { message.sentAt }
    var senderID: String { message.senderID }
    var isOutgoing: Bool { message.isOutgoing }
    var caption: String { message.body }
    var attachment: StoredAttachment? { message.attachment }
    var linkPreview: StoredLinkPreview? { message.linkPreview }
}

// One account's chat, one kind, as a window of pages that grows both ways. Every result is checked against the
// account and the library's generation once its read returns, so a page read for another account, or before a
// restart, is dropped.
@MainActor @Observable
final class ChatMediaLibrary {
    let accountID: String
    let chatID: String
    let kind: ChatLibraryKind
    let pageSize: Int
    // Oldest first.
    private(set) var items: [ChatLibraryItem] = []
    private(set) var isLoading = false
    private(set) var failed = false
    private(set) var hasOlder = false
    private(set) var hasNewer = false

    @ObservationIgnored private weak var source: (any ChatLibrarySource)?
    @ObservationIgnored private var older: ChatLibraryCursor? { didSet { hasOlder = older != nil } }
    @ObservationIgnored private var newer: ChatLibraryCursor? { didSet { hasNewer = newer != nil } }
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var queued: [Step] = []

    private enum Step { case older, newer, refresh }

    init(source: any ChatLibrarySource, accountID: String, chatID: String, kind: ChatLibraryKind, pageSize: Int = 60) {
        self.source = source
        self.accountID = accountID
        self.chatID = chatID
        self.kind = kind
        self.pageSize = max(1, pageSize)
    }

    // Replaces the window: the newest page, or the page around `messageID`. Anything still in flight is dropped.
    func start(around messageID: String? = nil) async {
        clear()
        started = true
        let token = generation
        let window: ChatLibraryWindow = messageID.map { .around(messageID: $0) } ?? .newest
        guard let page = await read(window, limit: messageID == nil ? pageSize : max(1, pageSize / 2)) else {
            if token == generation, started { failed = true }
            return
        }
        items = page.items.map(ChatLibraryItem.init)
        older = page.older
        newer = page.newer
        await drain()
    }

    // Each runs after the read in flight, once however often it is asked for meanwhile.
    func loadOlder() async { await perform(.older) }
    func loadNewer() async { await perform(.newer) }
    // Rereads the held window: new and changed items appear and retracted ones go, without moving its ends.
    func refresh() async { await perform(.refresh) }

    func clear() {
        generation += 1
        started = false
        queued = []
        items = []
        older = nil
        newer = nil
        isLoading = false
        failed = false
    }

    func index(of messageID: String) -> Int? { items.firstIndex { $0.id == messageID } }

    private func perform(_ step: Step) async {
        guard started else { return }
        if !queued.contains(step) { queued.append(step) }
        await drain()
    }

    private func drain() async {
        while started, !isLoading, !queued.isEmpty {
            let step = queued.removeFirst()
            guard await run(step) else { return }
        }
    }

    // False when the library was cleared or restarted meanwhile: that operation owns what runs next.
    private func run(_ step: Step) async -> Bool {
        let token = generation
        switch step {
        case .older:
            guard let cursor = older else { return true }
            guard let page = await read(.before(cursor), limit: pageSize) else { return token == generation }
            let known = Set(items.map(\.id))
            items.insert(contentsOf: page.items.filter { !known.contains($0.id) }.map(ChatLibraryItem.init), at: 0)
            older = page.older
        case .newer:
            guard let cursor = newer else { return true }
            guard let page = await read(.after(cursor), limit: pageSize) else { return token == generation }
            let known = Set(items.map(\.id))
            items.append(contentsOf: page.items.filter { !known.contains($0.id) }.map(ChatLibraryItem.init))
            newer = page.newer
        case .refresh:
            let limit = min(MessageStore.chatLibraryLimit, items.count + pageSize)
            guard let page = await read(.span(from: older, through: newer), limit: limit) else { return token == generation }
            let refreshed = page.items.map(ChatLibraryItem.init)
            if refreshed != items { items = refreshed }
            older = page.older
            newer = page.newer
        }
        return true
    }

    // Nil when the read failed or the account or generation changed meanwhile; another account empties the library.
    private func read(_ window: ChatLibraryWindow, limit: Int) async -> ChatLibraryPage? {
        guard let source, source.accountID == accountID else { clear(); return nil }
        let token = generation
        isLoading = true
        let page: ChatLibraryPage?
        do {
            page = try await source.chatLibraryPage(accountID: accountID, chatID: chatID, kind: kind, window: window, limit: limit)
        } catch { page = nil }
        guard token == generation else { return nil }
        isLoading = false
        guard source.accountID == accountID else { clear(); return nil }
        return page
    }
}

@MainActor
protocol ChatLibraryCountSource: AnyObject {
    var accountID: String { get }
    func chatLibraryCount(accountID: String, chatID: String) async throws -> Int
}

// The rows a chat's three library lists show together, and whose they are.
struct ChatLibraryCount: Equatable {
    let accountID: String
    let chatID: String
    let rows: Int

    // Nil for another account's or chat's count, and for an empty library.
    func shown(account: String, chat: String) -> Int? { accountID == account && chatID == chat && rows > 0 ? rows : nil }
}

// Counts one chat's library at once and after each change, one count at a time: changes during a count or the pause
// after it lead to a single count more. The pause grows with the time a count takes, so counting a very long chat
// never takes more than a small part of the store's and the processor's time.
@MainActor
struct ChatLibraryCounter<C: Clock> where C.Duration == Duration {
    static var shortestPause: Duration { .seconds(2) }
    static var pausePerCount: Int { 10 }

    let source: any ChatLibraryCountSource
    let accountID: String
    let chatID: String
    let clock: C

    func follow(_ changes: AsyncStream<Void>, show: (ChatLibraryCount) -> Void) async {
        for await _ in changes {
            let started = clock.now
            // A count the store refuses, as it does while parked, is made again after the chat's next change.
            let rows = try? await source.chatLibraryCount(accountID: accountID, chatID: chatID)
            guard !Task.isCancelled else { return }
            if let rows, source.accountID == accountID { show(ChatLibraryCount(accountID: accountID, chatID: chatID, rows: rows)) }
            let pause = max(Self.shortestPause, started.duration(to: clock.now) * Self.pausePerCount)
            do { try await clock.sleep(for: pause) } catch { return }
        }
    }
}

// The libraries the model has handed out, held weakly: an open one rereads when its chat's timeline does, and every
// one empties when the account changes.
@MainActor
final class ChatLibraryRegistry {
    private struct Entry { weak var library: ChatMediaLibrary? }
    private struct Listener { let account: String, chatID: String, changed: AsyncStream<Void>.Continuation }
    private var entries: [Entry] = []
    private var listeners: [UUID: Listener] = [:]

    func add(_ library: ChatMediaLibrary) {
        entries = entries.filter { $0.library != nil } + [Entry(library: library)]
    }

    // One element at once, then one for each change; changes nobody has taken yet count as one.
    func changes(of chatID: String, account: String) -> AsyncStream<Void> {
        let (stream, changed) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        listeners[id] = Listener(account: account, chatID: chatID, changed: changed)
        changed.onTermination = { [weak self] _ in Task { @MainActor in self?.listeners[id] = nil } }
        changed.yield()
        return stream
    }

    func chatChanged(_ chatID: String, account: String) {
        for listener in listeners.values where listener.chatID == chatID && listener.account == account { listener.changed.yield() }
        for case let library? in entries.map(\.library) where library.chatID == chatID && library.accountID == account {
            Task { await library.refresh() }
        }
    }

    func accountChanged(to account: String) {
        for case let library? in entries.map(\.library) where library.accountID != account { library.clear() }
        entries = entries.filter { $0.library.map { $0.accountID == account } ?? false }
    }
}

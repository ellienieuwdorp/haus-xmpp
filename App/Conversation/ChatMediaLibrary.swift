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

// The libraries the model has handed out, held weakly: an open one rereads when its chat's timeline does, and every
// one empties when the account changes.
@MainActor
final class ChatLibraryRegistry {
    private struct Entry { weak var library: ChatMediaLibrary? }
    private var entries: [Entry] = []

    func add(_ library: ChatMediaLibrary) {
        entries = entries.filter { $0.library != nil } + [Entry(library: library)]
    }

    func chatChanged(_ chatID: String, account: String) {
        for case let library? in entries.map(\.library) where library.chatID == chatID && library.accountID == account {
            Task { await library.refresh() }
        }
    }

    func accountChanged(to account: String) {
        for case let library? in entries.map(\.library) where library.accountID != account { library.clear() }
        entries = entries.filter { $0.library.map { $0.accountID == account } ?? false }
    }
}

import MessageStore
import MessagingCore

struct TimelinePage {
    var messages: [ChatMessage]
    var reactions: [String: [AuthenticatedReaction]] = [:]
    var receipts: [String: MessageEventKind] = [:]
    var reactableGroupMessages: Set<String> = []
    var unread: UnreadMessages?
    // Of the whole chat, as `OpenChatPage` has them.
    var hasOlder = false, hasNewer = false, unreadIsAhead = false
    var newestReceivedID: String?
    // `MessageStore.chatRevision` as the page was read.
    var revision = 0

    var reachesUnread: Bool { unread.map { first in messages.contains { $0.id == first.firstMessageID } } ?? true }

    // XEP-0333: a displayed marker covers every message before the one it names, which can be after the last of
    // `messages`; `displayed` is the newest such message known. `messages` are oldest first.
    static func receipts(for messages: [StoredMessage], events: [String: [MessageEvent]], displayed: ChatLibraryCursor? = nil) -> [String: MessageEventKind] {
        var result: [String: MessageEventKind] = [:]
        var isDisplayed = false
        for message in messages.reversed() where message.isOutgoing {
            let kinds = events[message.id]?.map(\.kind) ?? []
            isDisplayed = isDisplayed || kinds.contains(.displayed) || displayed.map { ChatLibraryCursor(message) <= $0 } ?? false
            result[message.id] = isDisplayed ? .displayed : kinds.contains(.delivered) ? .delivered : nil
        }
        return result
    }
}

// Pages for the first frame of a chat. One is shown only while nothing in its chat has changed since it was read and it
// reaches the first unread message, where the chat opens.
struct TimelinePageCache {
    // More rows than a full-height Mac window shows. The rest of the capacity keeps chats just scrolled away.
    static let prefetchLimit = 24, capacity = 32
    private var account = ""
    private var pages: [String: TimelinePage] = [:]
    private var order: [String] = []

    mutating func page(for chatID: String, account: String, revision: Int) -> TimelinePage? {
        guard isCurrent(chatID, account: account, revision: revision), let page = pages[chatID], page.reachesUnread else { return nil }
        return page
    }

    mutating func isCurrent(_ chatID: String, account: String, revision: Int) -> Bool {
        guard account == self.account, let page = pages[chatID] else { return false }
        order.removeAll { $0 == chatID }
        guard page.revision == revision else { pages[chatID] = nil; return false }
        order.append(chatID)
        return true
    }

    mutating func store(_ page: TimelinePage, for chatID: String, account: String) {
        if account != self.account { removeAll(); self.account = account }
        pages[chatID] = page
        order.removeAll { $0 == chatID }
        order.append(chatID)
        while order.count > Self.capacity { pages[order.removeFirst()] = nil }
    }

    mutating func removeAll() { account = ""; pages = [:]; order = [] }
}

extension AppModel {
    // A pinned chat's new row appears before its old one is gone, so rows are counted.
    func chatRowAppeared(_ chatID: String) {
        chatRowsOnScreen[chatID, default: 0] += 1
        prefetchTimelinePages()
    }

    func chatRowDisappeared(_ chatID: String) {
        guard let rows = chatRowsOnScreen[chatID] else { return }
        chatRowsOnScreen[chatID] = rows > 1 ? rows - 1 : nil
    }

    func cachedPage(for chatID: String) -> TimelinePage? {
        guard let store else { return nil }
        return timelinePages.page(for: chatID, account: accountID, revision: store.chatRevision(accountID: accountID, chatID: chatID))
    }

    private var mayPrefetch: Bool { transportWanted && !quiescing && lifecycle.windowVisible }

    // One chat at a time so an open waits on at most one read. Each is chosen as the one before it is done, so a chat
    // scrolled away is not read. Counted as an operation so a background transition joins it.
    func prefetchTimelinePages() {
        guard !prefetchingPages, mayPrefetch else { return }
        prefetchingPages = true
        engine.activeOperations += 1
        Task {
            defer { prefetchingPages = false; engine.activeOperations -= 1 }
            var tried: Set<[String]> = []
            while mayPrefetch, let store {
                let account = accountID
                let shown = chats.filter { chatRowsOnScreen[$0.id] != nil }.prefix(TimelinePageCache.prefetchLimit)
                guard let chat = shown.map(\.id).first(where: {
                    $0 != openChatID && !tried.contains([account, $0])
                        && !timelinePages.isCurrent($0, account: account, revision: store.chatRevision(accountID: account, chatID: $0))
                }) else { return }
                tried.insert([account, chat])
                guard let page = try? await readPage(store: store, account: account, chat: chat), mayPrefetch, accountID == account else { continue }
                timelinePages.store(page, for: chat, account: account)
                await prefetchThumbnails(page, account: account)
            }
        }
    }

    private func readPage(store: MessageStore, account: String, chat: String) async throws -> TimelinePage {
        let request = TimelineWindow().request(opensAtUnread: true)
        let stored = try await store.openChatPage(accountID: account, chatID: chat, boundary: nil, window: request.window)
        return try await loadTimeline(store: store, account: account, chat: chat, stored: stored)
    }

    func loadTimeline(store: MessageStore, account: String, chat: String, stored: OpenChatPage) async throws -> TimelinePage {
        var page = try await projectTimeline(stored.messages, store: store, account: account, chat: chat, endsWithNewest: !stored.hasNewer)
        (page.unread, page.newestReceivedID, page.revision) = (stored.unread, stored.newestReceivedID, stored.revision)
        (page.hasOlder, page.hasNewer, page.unreadIsAhead) = (stored.hasOlder, stored.hasNewer, stored.oldestIsAhead)
        return page
    }

    // Messages as the timeline shows them, whether they follow each other in the chat or match a search.
    func projectTimeline(_ storedMessages: [StoredMessage], store: MessageStore, account: String, chat: String,
                         endsWithNewest: Bool) async throws -> TimelinePage {
        let isGroup = isGroup(chat)
        var reactions: [String: [AuthenticatedReaction]] = [:]
        // One bounded query: reactions, receipts, retractions and corrections together.
        let events = try await store.eventsForChat(accountID: account, chatID: chat, messageIDs: Set(storedMessages.map(\.id)))
        for (id, events) in events {
            let projected = events.compactMap(AuthenticatedReaction.init)
            if !projected.isEmpty { reactions[id] = projected }
        }
        var groupTargets: [String: ChatMessage] = [:]
        if isGroup {
            for message in storedMessages where message.encryptionProfile == "modern" {
                if let reference = try await store.reactionReference(accountID: account, messageID: message.id),
                   try await store.reactionTarget(accountID: account, chatID: chat, wireID: reference)?.id == message.id {
                    groupTargets[reference] = message.applying(events[message.id] ?? [])
                }
            }
        }
        let returned = try await store.returnedRevisions(accountID: account, chatID: chat)
        let wordless = try await store.originals(ofWordlessReplies: storedMessages)
        let displayed = endsWithNewest ? nil : try await store.newestDisplayed(accountID: account, chatID: chat)
        let messages = storedMessages.map {
            $0.applying(events[$0.id] ?? [], returned: returned[$0.id]).quoting(from: groupTargets, wordless: wordless)
        }
        return TimelinePage(messages: messages, reactions: reactions,
                            receipts: TimelinePage.receipts(for: storedMessages, events: events, displayed: displayed),
                            reactableGroupMessages: Set(groupTargets.values.map(\.id)))
    }

    // The newest photos and videos, so their bubbles are not placeholders in the first frame: at most what a screen shows.
    private func prefetchThumbnails(_ page: TimelinePage, account: String) async {
        for message in page.messages.suffix(12).filter({ $0.attachment.map { $0.isImage || $0.isVideo } ?? false }).suffix(4) {
            guard mayPrefetch, accountID == account, let attachment = message.attachment,
                  let url = files?.cached(attachment, messageID: message.id) else { continue }
            _ = await AttachmentThumbnails.image(for: url, mediaType: attachment.mediaType)
        }
    }
}

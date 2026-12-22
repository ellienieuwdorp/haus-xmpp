import Foundation
import MessageStore

extension AppModel {
    // Answers whether older messages may still come: the store's first, then the server's archive. A list that has not shown
    // the last page yet, so whose oldest message `first` is not, gets no other: that could take its reader's away.
    @discardableResult
    func loadOlderMessages(ofResults: Bool = false, before first: String? = nil) async -> Bool {
        guard first == nil || first == listed(ofResults).first?.id else { return true }
        if ofResults { return await timelineFilter.loadOlder() }
        guard openChatID != nil else { return false }
        guard timelineWindow.step == nil else { return true }
        guard timelineWindow.hasOlder else { return requestEarlierHistory() }
        await moveTimeline(.older)
        return true
    }

    func loadNewerMessages(ofResults: Bool = false, after last: String? = nil) async {
        guard last == nil || last == listed(ofResults).last?.id else { return }
        if ofResults { return await timelineFilter.loadNewer() }
        guard openChatID != nil, timelineWindow.step == nil, timelineWindow.listing.hasNewer else { return }
        await moveTimeline(.newer)
    }

    private func listed(_ ofResults: Bool) -> [ChatMessage] { ofResults ? timelineFilter.results?.page.messages ?? [] : messages }

    // The first unread message while that is still ahead; asked again on the way to it, and after it, the newest.
    func showNewestMessages(ofResults: Bool = false) async {
        if ofResults { return await timelineFilter.showNewest() }
        guard openChatID != nil else { return }
        if timelineWindow.unreadIsAhead, let first = openUnread.boundary, timelineWindow.step != .around(first) {
            await moveTimeline(.around(first))
        } else {
            openUnread.wentToNewest()
            await moveTimeline(.newest)
        }
    }

    func showMessages(around messageID: String) async {
        guard openChatID != nil else { return }
        await moveTimeline(.around(messageID))
    }

    // A later step replaces one still loading.
    private func moveTimeline(_ step: TimelineWindow.Step) async {
        timelineWindow.go(step)
        await refresh(.openChat)
        timelineWindow.abandon(step)
    }

    func requestEarlierHistory() -> Bool {
        guard let chat = openChatID else { return false }
        timelineWindow.awaitOlder()
        return requestEarlierHistory(of: chat)
    }

    func timelineFollowsNewest(_ follows: Bool) { timelineWindow.followsNewest = follows }

    // The reader goes to the message in the load that shows it.
    func ownMessageStored(in chatID: String, account: String) {
        guard accountID == account, openChatID == chatID else { return }
        openUnread.messageSent()
        timelineWindow.messageSent()
    }

    // The unread boundary and the page are one snapshot, so nothing on the page is marked read before it is asked about.
    func loadOpenChat(store: MessageStore, account: String, chat: String, unlessLoaded: Bool = false) async throws {
        let catchUp = unreadCatchUp, starts = readingStarts, asked = openUnread.boundary
        let reader = timelineWindow.reader?().flatMap { id in messages.first { $0.id == id } }.map(ChatLibraryCursor.init)
        let request = timelineWindow.request(opensAtUnread: openUnread.opensAtUnread, reader: reader)
        let stored = try await store.openChatPage(accountID: account, chatID: chat, boundary: asked, window: request.window)
        guard accountID == account, openChatID == chat else { return }
        let page = try await loadTimeline(store: store, account: account, chat: chat, stored: stored)
        guard accountID == account, openChatID == chat, timelineWindow.isCurrent(request), !unlessLoaded || messagesLoadedFor != chat else { return }
        // A load from before reading started again cannot end the catch-up that reading waits for.
        openUnread.loaded(.init(asked: asked, oldest: stored.oldest?.messageID, firstUnread: stored.unread?.firstMessageID,
                                newestReceived: page.newestReceivedID, catchUp: starts == readingStarts ? catchUp : .running,
                                uptime: .seconds(ProcessInfo.processInfo.systemUptime)))
        timelineWindow.took(page, for: request)
        publishTimeline(page, chat: chat)
    }
}

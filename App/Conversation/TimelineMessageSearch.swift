import Foundation
import MessageStore

@MainActor protocol TimelineHistory: AnyObject {
    var accountID: String { get }
    var messagesLoadedFor: String? { get }
    var oldestLoadedMessageID: String? { get }
    var openUnread: OpenChatUnread { get }
    func hasLoaded(_ messageID: String) -> Bool
    func loadOlderMessages(all: Bool) async -> Bool
    func isBackfilling(chat: String) -> Bool
    func quotedMessageID(_ reference: String, in chatID: String) async -> String?
    // `stored` when it is only out of the timeline's reach.
    func couldNotShowMessage(stored: Bool)
}

enum TimelineJumpTarget: Equatable {
    // Listed by search, the starred filter or the media overview, so it is stored unless it was removed since.
    case listed(String)
    // What a reply names, which history may still bring in.
    case quoted(String)

    var reference: String {
        switch self { case .listed(let reference), .quoted(let reference): reference }
    }
}

extension AppModel: TimelineHistory {
    var oldestLoadedMessageID: String? { messages.first?.id }
    func hasLoaded(_ messageID: String) -> Bool { messages.contains { $0.id == messageID } }
    func loadWholeWindow(of chatID: String, while wanted: () -> Bool) async {
        await TimelineMessageSearch(history: self, chatID: chatID, clock: ContinuousClock()).loadWholeWindow(while: wanted)
    }
    func couldNotShowMessage(stored: Bool) {
        error = stored ? "This message is too far back to show in the chat." : "This message isn’t on this \(ThisDevice.noun)."
    }
}

// Pages older history in until a message turns up. Each round raises the window a page or backfills archive pages; a
// round may bring nothing yet, so only several empty rounds in a row, or the history saying nothing more can come, end
// it. A quote that names nothing yet is resolved again after each round; the timeline settles its rows.
@MainActor struct TimelineMessageSearch<C: Clock> where C.Duration == Duration {
    let history: any TimelineHistory
    let chatID: String
    let clock: C

    func find(_ wanted: TimelineJumpTarget, isShown: (String) -> Bool, settle: (String?) async -> Void) async -> String? {
        let account = history.accountID
        var target = await resolve(wanted)
        var idle = 0
        for _ in 0..<40 {
            guard isOpen(in: account) else { break }
            if target == nil, case .listed = wanted { break }
            if let target, isShown(target) || history.hasLoaded(target) { break }
            let (arrived, more) = await loadOlder(in: account)
            idle = arrived ? 0 : idle + 1
            guard arrived || more && idle < 3 else { break }
            if arrived { await settle(target) }
            if target == nil, isOpen(in: account) { target = await resolve(wanted) }
        }
        await settle(target)
        guard isOpen(in: account) else { return nil }
        if let target, isShown(target) { return target }
        if target.map(history.hasLoaded) != true { history.couldNotShowMessage(stored: target != nil) }
        return nil
    }

    // `loadOlderMessages` answers true without loading while a page is already coming in, so it is asked again.
    func loadWholeWindow(while wanted: () -> Bool) async {
        let account = history.accountID
        for _ in 0..<100 {
            guard !Task.isCancelled, history.accountID == account, wanted() else { return }
            if history.messagesLoadedFor == chatID, await !history.loadOlderMessages(all: true) { return }
            do { try await clock.sleep(for: .milliseconds(100)) } catch { return }
        }
    }

    // A loaded message needs no turn for the store, in which the chat would show at its old place.
    private func resolve(_ wanted: TimelineJumpTarget) async -> String? {
        if case .listed(let id) = wanted, history.hasLoaded(id) { return id }
        return await history.quotedMessageID(wanted.reference, in: chatID)
    }

    private func isOpen(in account: String) -> Bool {
        !Task.isCancelled && history.accountID == account && history.messagesLoadedFor == chatID
    }

    private func loadOlder(in account: String) async -> (arrived: Bool, more: Bool) {
        let oldest = history.oldestLoadedMessageID
        let more = await history.loadOlderMessages(all: false)
        // A window raise has reloaded by now; an archive backfill pages in over time.
        var deadline = clock.now.advanced(by: .seconds(1))
        while history.oldestLoadedMessageID == oldest, isOpen(in: account) {
            if history.isBackfilling(chat: chatID) { deadline = clock.now.advanced(by: .seconds(1)) }
            guard clock.now < deadline else { break }
            do { try await clock.sleep(for: .milliseconds(100)) } catch { break }
        }
        return (history.oldestLoadedMessageID != oldest, more)
    }
}

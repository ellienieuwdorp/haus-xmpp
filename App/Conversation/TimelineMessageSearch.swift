import Foundation
import MessageStore

@MainActor protocol TimelineHistory: AnyObject {
    var accountID: String { get }
    var messagesLoadedFor: String? { get }
    var oldestLoadedMessageID: String? { get }
    func hasLoaded(_ messageID: String) -> Bool
    func loadOlderMessages(all: Bool) async -> Bool
    func isBackfilling(chat: String) -> Bool
    func quotedMessageID(_ reference: String, in chatID: String) async -> String?
}

extension AppModel: TimelineHistory {
    var oldestLoadedMessageID: String? { messages.first?.id }
    func hasLoaded(_ messageID: String) -> Bool { messages.contains { $0.id == messageID } }
}

// Pages older history in until a message turns up. Each round raises the window a page or backfills archive pages; a
// round may bring nothing yet, so only several empty rounds in a row, or the history saying nothing more can come, end
// it. `resolve` is asked again after each round while it names nothing; the timeline settles its rows.
@MainActor struct TimelineMessageSearch<C: Clock> where C.Duration == Duration {
    let history: any TimelineHistory
    let chatID: String
    let clock: C

    func find(resolve: () async -> String?, isShown: (String) -> Bool, settle: (String?) async -> Void) async -> String? {
        let account = history.accountID
        func stillOpen() -> Bool { !Task.isCancelled && history.accountID == account && history.messagesLoadedFor == chatID }
        var target = await resolve()
        var idle = 0
        for _ in 0..<40 {
            guard stillOpen() else { break }
            if let target, isShown(target) || history.hasLoaded(target) { break }
            let oldest = history.oldestLoadedMessageID
            let more = await history.loadOlderMessages(all: false)
            // A window raise has reloaded by now; an archive backfill pages in over time.
            var deadline = clock.now.advanced(by: .seconds(1))
            while history.oldestLoadedMessageID == oldest, stillOpen() {
                if history.isBackfilling(chat: chatID) { deadline = clock.now.advanced(by: .seconds(1)) }
                guard clock.now < deadline else { break }
                do { try await clock.sleep(for: .milliseconds(100)) } catch { break }
            }
            if history.oldestLoadedMessageID == oldest {
                idle += 1
                guard more, idle < 3 else { break }
            } else {
                idle = 0
                await settle(target)
            }
            if target == nil, stillOpen() { target = await resolve() }
        }
        await settle(target)
        guard stillOpen(), let target, isShown(target) else { return nil }
        return target
    }
}

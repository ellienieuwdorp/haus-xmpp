import Foundation
import MessageStore

@MainActor protocol TimelineHistory: AnyObject {
    var accountID: String { get }
    var messagesLoadedFor: String? { get }
    var oldestLoadedMessageID: String? { get }
    var openUnread: OpenChatUnread { get }
    // Another value once anything in the open chat has changed.
    var openChatRevision: Int { get }
    func hasLoaded(_ messageID: String) -> Bool
    func showMessages(around messageID: String) async
    // Answers whether the server's archive may bring older messages in.
    func requestEarlierHistory() -> Bool
    func isBackfilling(chat: String) -> Bool
    func quotedMessageID(_ reference: String, in chatID: String) async -> String?
    func timelineFollowsNewest(_ follows: Bool)
    func messageIsMissing()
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
    var openChatRevision: Int { openChatID.flatMap { store?.chatRevision(accountID: accountID, chatID: $0) } ?? 0 }
    func hasLoaded(_ messageID: String) -> Bool { messages.contains { $0.id == messageID } }
    func messageIsMissing() { error = "This message isn’t on this \(ThisDevice.noun)." }
}

// Brings the part of the chat around a message in, however far back it is. A quote that names nothing stored yet waits
// for the archive: each round asks it for older messages and resolves the quote again. Several rounds in a row that bring
// nothing, or the archive having no more, end it.
@MainActor struct TimelineMessageSearch<C: Clock> where C.Duration == Duration {
    let history: any TimelineHistory
    let chatID: String
    let clock: C

    // Nil when the message is not to be found, which the reader is told, or when the chat has closed meanwhile.
    func load(_ wanted: TimelineJumpTarget) async -> String? {
        let account = history.accountID
        var target = await resolve(wanted)
        if target == nil, case .quoted = wanted { target = await awaitArchive(for: wanted, in: account) }
        guard isOpen(in: account) else { return nil }
        if let target, !history.hasLoaded(target) {
            await history.showMessages(around: target)
            guard isOpen(in: account) else { return nil }
        }
        guard let target, history.hasLoaded(target) else {
            history.messageIsMissing()
            return nil
        }
        return target
    }

    private func awaitArchive(for wanted: TimelineJumpTarget, in account: String) async -> String? {
        var idle = 0
        for _ in 0..<40 {
            guard isOpen(in: account) else { return nil }
            let revision = history.openChatRevision
            let more = history.requestEarlierHistory()
            var deadline = clock.now.advanced(by: .seconds(1))
            while history.openChatRevision == revision, isOpen(in: account) {
                if history.isBackfilling(chat: chatID) { deadline = clock.now.advanced(by: .seconds(1)) }
                guard more, clock.now < deadline else { break }
                do { try await clock.sleep(for: .milliseconds(100)) } catch { return nil }
            }
            let arrived = history.openChatRevision != revision
            if arrived, let target = await resolve(wanted) { return target }
            idle = arrived ? 0 : idle + 1
            guard more, idle < 3 else { return nil }
        }
        return nil
    }

    // A loaded message needs no turn for the store, in which the chat would show at its old place.
    private func resolve(_ wanted: TimelineJumpTarget) async -> String? {
        if case .listed(let id) = wanted, history.hasLoaded(id) { return id }
        return await history.quotedMessageID(wanted.reference, in: chatID)
    }

    private func isOpen(in account: String) -> Bool {
        !Task.isCancelled && history.accountID == account && history.messagesLoadedFor == chatID
    }
}

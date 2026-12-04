import UIKit

// Every jump to a message: from a quote, a search hit, a starred message and the media overview.
extension ConversationTimelineController {
    func setChat(_ chatID: String, history: (any TimelineHistory)?, onShowQuote: @escaping () -> Void) {
        jump.onStart = onShowQuote
        guard chatID != jump.chatID || history?.accountID != jump.accountID || history !== jump.history else { return }
        jump.search?.cancel()
        jump = TimelineQuoteJump(history: history, chatID: chatID, accountID: history?.accountID, onStart: onShowQuote)
    }

    func show(_ target: TimelineJumpTarget) {
        guard let history = jump.history else { return }
        let chatID = jump.chatID, account = jump.accountID
        history.openUnread.jump()
        if listsResults, case .listed(let id) = target {
            view.window?.endEditing(true)
            keepPlace(of: id)
        }
        jump.onStart()
        jump.search?.cancel()
        jump.search = Task { [weak self] in
            let search = TimelineMessageSearch(history: history, chatID: chatID, clock: ContinuousClock())
            let found = await search.find(target, isShown: { self?.showsInPlace($0) == true }, settle: { await self?.settle(showing: $0) })
            guard !Task.isCancelled else { return }
            history.openUnread.landed()
            guard let self else { return }
            guard let found, jump.chatID == chatID, history.accountID == account else { return reportSeen() }
            reveal(found)
        }
    }

    var listsResults: Bool { rows.last?.message.isResult == true }

    private func showsInPlace(_ id: String) -> Bool { !listsResults && rowsByID[id] != nil }

    // SwiftUI hands the timeline the model's rows in a later turn of the main queue.
    private func settle(showing target: String?) async {
        for _ in 0..<50 {
            if let target, showsInPlace(target) { return }
            let awaited = target.map { jump.history?.hasLoaded($0) == true } ?? false
            if !awaited, !listsResults, rows.first?.message.id == jump.history?.oldestLoadedMessageID { return }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
        }
    }

    // Another screen asked for a message of this chat and has left it on top again.
    func showRequestedMessage() {
        guard let media, case .message(jump.chatID, let id) = media.conversationIntent else { return }
        media.conversationIntent = nil
        show(.listed(id))
    }
}

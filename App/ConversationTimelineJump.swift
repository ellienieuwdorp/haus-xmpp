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
        jump.search?.cancel()
        jump.search = Task { [weak self] in
            let search = TimelineMessageSearch(history: history, chatID: chatID, clock: ContinuousClock())
            // Loaded first, so the search closes onto the part of the chat the message is in.
            let found = await search.load(target)
            guard !Task.isCancelled else { return }
            self?.jump.onStart()
            await self?.settle(showing: found)
            guard !Task.isCancelled else { return }
            history.openUnread.landed()
            guard let self else { return }
            guard let found, jump.chatID == chatID, history.accountID == account else { return reportSeen() }
            reveal(found)
        }
    }

    // The message a load must keep, and what is around it: where a jump goes, or the first one in sight.
    var readerID: String? {
        if listsResults { return filterPlace.rowID }
        let shown = collectionView.indexPathsForVisibleItems.sorted().compactMap { dataSource.itemIdentifier(for: $0) }
        return jump.scrollTarget ?? heldRow?.id ?? shown.first(where: TimelineScrollPolicy.canAnchor)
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

extension ConversationTimelineController {
    // A listed result stays where it is while the chat comes back around it.
    func keepPlace(of id: String) {
        guard let row = visibleAnchor(where: { shown, _ in shown == id }), row.id == id else { return }
        let distance = row.distanceFromTop - collectionView.adjustedContentInset.top
        filterPlace.returns(to: .row(TimelineAnchor(id: id, distanceFromTop: distance), bottomInset))
    }

    // From far off the slide covers only the last screen, so it never lays out every cell on the way.
    func reveal(_ id: String) {
        guard dataSource.indexPath(for: id) != nil else { return }
        unread?.jump()
        let start = collectionView.contentOffset.y
        center(id)
        let end = collectionView.contentOffset.y
        highlight(id)
        let travel = min(abs(end - start), collectionView.bounds.height)
        guard view.window != nil, !UIAccessibility.isReduceMotionEnabled, travel > 0.5 else { return landed(on: id) }
        // A slide still running would end inside the scroll below, and its end would count as the landing.
        collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        // Until it lands, a layout or inset change must not take the timeline back to the newest message.
        (followsBottom, jump.scrollTarget) = (false, id)
        collectionView.contentOffset.y = viewport.clamped(end + (start > end ? travel : -travel))
        collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: end), animated: true)
    }

    func scrollToBottom() {
        // A cell that sizes itself as it comes on screen changes the content height, so this settles until it holds.
        if let last = typing != nil ? TimelineItems.typingID : rows.last?.message.id, let path = dataSource.indexPath(for: last) {
            collectionView.scrollToItem(at: path, at: .bottom, animated: false)
            collectionView.layoutIfNeeded()
        }
        for _ in 0..<3 {
            let bottom = viewport.clamped(.greatestFiniteMagnitude)
            guard abs(collectionView.contentOffset.y - bottom) > 0.5 else { break }
            collectionView.contentOffset.y = bottom
            collectionView.layoutIfNeeded()
        }
        recordBottomEdge()
    }

    var showsJumpToNewest: Bool { newestJump.isShown }

    func updateJumpToNewest() {
        let port = viewport
        newestJump.show(listing.hasNewer || TimelineScrollPolicy.showsJumpToNewest(in: port, followsBottom: followsBottom),
                        ifUnread: listing.hasNewer || TimelineScrollPolicy.showsJumpToNewest(in: port, followsBottom: followsBottom, hasUnread: true))
    }

    // At once, as on the Mac: a slide from up in history would cross cells that were never drawn.
    func jumpToNewest() {
        // A quote jump still sliding would otherwise re-centre the quoted message on the next update.
        jump.search?.cancel()
        (jump.scrollTarget, heldRow) = (nil, nil)
        unread?.landed()
        let target = TimelineScrollPolicy.jumpTarget(unreadTop: unreadTop, visibleHeight: viewport.visibleHeight)
        let divider = target == .unread ? unreadRow : nil
        guard divider != nil || !listing.hasNewer else {
            jump.focusesList = true
            return onShowNewest()
        }
        if divider == nil { unread?.wentToNewest() }
        place {
            if let divider { scroll(to: divider) } else { scrollToBottom() }
            followsBottom = divider == nil || viewport.distanceFromBottom < 1 && !listing.hasNewer
        }
        focusVoiceOver(on: divider?.id ?? rows.last?.message.id)
    }

    // The list the button asked for took the place of the one it was in.
    func focusReplacedList() {
        guard jump.focusesList else { return }
        jump.focusesList = false
        if case .message(let id) = listing.place { focusVoiceOver(on: id) } else { focusVoiceOver(on: rows.last?.message.id) }
    }

    // VoiceOver's focus was on the button, which may go.
    private func focusVoiceOver(on id: String?) {
        guard UIAccessibility.isVoiceOverRunning, let path = id.flatMap(dataSource.indexPath) else { return }
        UIAccessibility.post(notification: .layoutChanged, argument: collectionView.cellForItem(at: path))
    }
}

import AppKit
import MessageStore
import SwiftUI

// Owns the open chat's rows and what the bars and menus read; `MacTimelineTableController` shows them. Each observed
// change reaches the table in a main-queue turn of its own, and the table measures, applies and positions in one turn
// (`commit`).
@MainActor @Observable final class MacTimelineController {
    private(set) var isLoaded = false
    private(set) var items: [MacTimelineItem] = []
    @ObservationIgnored private(set) var rows: [TimelineRow] = []
    @ObservationIgnored private(set) var typing: TimelineTyping?
    @ObservationIgnored private(set) var loadingEarlier = false
    @ObservationIgnored private(set) var holdsNewest = false
    @ObservationIgnored private(set) var listing = TimelineListing()
    private(set) var isGroup = false
    // These two and `dayChip` change from scroll and resize callbacks, so their views use `.animation(_:value:)`, never
    // `withAnimation`: an animated transaction during a window resize would make SwiftUI re-widen the window every
    // frame until AppKit aborts.
    private var isFarFromNewest = false
    private var isShortOfNewest = false
    private(set) var highlightedID: String?
    private(set) var dayChip: TimelineScrollPolicy.DayChip?
    @ObservationIgnored private(set) var dayChipFade = 0.2
    private(set) var searching = false
    private(set) var query = ""
    private(set) var starredOnly = false
    // Kept when focus moves elsewhere, so coming back finds it.
    private(set) var focusedID: String?
    @ObservationIgnored private(set) var focusedByKey = false
    private(set) var hasKeyboardFocus = false
    @ObservationIgnored var onEscape: () -> Void = {}
    @ObservationIgnored var onTab: () -> Void = {}
    @ObservationIgnored var onShown: (TimelineMessage) -> Void = { _ in }
    @ObservationIgnored var onHidden: (String) -> Void = { _ in }

    @ObservationIgnored let table: MacTimelineTableController
    @ObservationIgnored private let model: AppModel
    @ObservationIgnored private let chatID: String
    @ObservationIgnored private let makePresenter: () -> ConversationPresenter
    @ObservationIgnored private var indexByID: [String: Int] = [:]
    @ObservationIgnored private var olderRequests = TimelineScrollPolicy.OlderHistoryRequests()
    // Only the latest registered observation applies, so an out-of-turn update leaves no second chain of observations.
    @ObservationIgnored private var observation = 0
    @ObservationIgnored private var readerMovedAt: ContinuousClock.Instant?
    @ObservationIgnored private var dayChipIdle: Task<Void, Never>?
    @ObservationIgnored private var highlightEnd: Task<Void, Never>?
    @ObservationIgnored private var revealing: Task<Void, Never>?
    // Where the reader left the chat for a search, and which part of it was loaded.
    @ObservationIgnored private var unfiltered: (place: MacTimelinePlace, listing: TimelineListing.ID)?
    @ObservationIgnored private var loadingNewer = false

    static let topMargin: CGFloat = 12
    // The jump-to-newest circle's trailing edge lines up with the composer's, and the scroller stops `jumpClearance`
    // above the composer so the two never sit side by side; the 44 pt hit target adds 4 pt round the 36 pt circle.
    static let jumpTrailing: CGFloat = 12, jumpBottom: CGFloat = 8, jumpClearance = jumpBottom + 44 + 4

    init(model: AppModel, chatID: String, presenter: @escaping () -> ConversationPresenter) {
        self.model = model
        self.chatID = chatID
        makePresenter = presenter
        table = MacTimelineTableController()
        table.timeline = self
        table.context.uploads = model.uploadProgress
        let content = observe()
        apply(content)
        table.reload(content, at: .opening)
        #if DEBUG
        Self.current = self
        #endif
    }

    private func observe() -> MacTimelineContent {
        observation += 1
        let token = observation
        return withObservationTracking {
            guard model.messagesLoadedFor == chatID else { return MacTimelineContent() }
            model.timelineWindow.reader = { [weak self] in self?.readerID }
            let presenter = filtered(makePresenter())
            let rows = TimelineItems.rows(for: presenter.timelineMessages, firstUnreadID: presenter.firstUnreadID, albums: presenter.showsWholeChat)
            return MacTimelineContent(isLoaded: true, rows: rows, typing: presenter.typing, loadingEarlier: presenter.loadingEarlier,
                                      isGroup: presenter.isGroup, holdsNewest: presenter.holdsNewest, listing: presenter.listing)
        } onChange: { [weak self] in
            // Called as the model is about to change, inside whatever is changing it: apply in a turn of our own.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.observation == token else { return }
                    self.update()
                }
            }
        }
    }

    var content: MacTimelineContent {
        MacTimelineContent(isLoaded: isLoaded, rows: rows, typing: typing, loadingEarlier: loadingEarlier, isGroup: isGroup,
                           holdsNewest: holdsNewest, listing: listing)
    }

    // Called by the table as it commits, so what the bars and menus read never runs ahead of the screen.
    func apply(_ content: MacTimelineContent) {
        if content.rows != rows || content.typing != typing || content.loadingEarlier != loadingEarlier {
            if content.rows != rows {
                indexByID = Self.indexByID(of: content.rows)
                Self.findLinks(in: content.rows)
            }
            rows = content.rows
            typing = content.typing
            loadingEarlier = content.loadingEarlier
            items = (loadingEarlier ? [.loadingEarlier] : []) + rows.map(MacTimelineItem.message) + (typing.map { [.typing($0)] } ?? [])
        }
        (holdsNewest, listing) = (content.holdsNewest, content.listing)
        if content.isGroup != isGroup { isGroup = content.isGroup }
        if content.isLoaded != isLoaded { isLoaded = content.isLoaded }
    }

    // Off the main thread, newest first, so rows built later read the links from `LinkScan`'s cache.
    private static func findLinks(in rows: [TimelineRow]) {
        let texts = rows.reversed().compactMap { $0.message.showsPlaceholder ? nil : $0.message.body }
        Task.detached(priority: .utility) {
            for text in texts { _ = LinkScan.links(in: text) }
        }
    }

    func update() {
        // Opening the chat, or coming back to it, ends the search that was running.
        if isFiltered, model.messagesLoadedFor == chatID { search() }
        var next = observe()
        // An older page that takes rows off the end shows at once in a gesture, and they go when it ends.
        if table.isLiveScrolling, let kept = keepingEnd(next) {
            next = kept
            table.holdUpdate()
        }
        guard next != content || table.isApplying else { return }
        if next.listing.id != listing.id, next.isLoaded, isLoaded { replace(with: next) } else { table.update(next) }
    }

    // Another part of the chat, a search's results, or the chat again after them. Results open at the newest; the chat
    // comes back with the reader's row where it was, unless another part of it was loaded meanwhile.
    private func replace(with next: MacTimelineContent) {
        if next.listing.id.isResults, !listing.id.isResults { unfiltered = (table.readerPlace(), listing.id) }
        var place: MacTimelinePlace = switch next.listing.place {
        case .opening: .opening
        case .newest: .newest
        case .message(let id): .centered(id)
        }
        if !next.listing.id.isResults {
            if let unfiltered, unfiltered.listing == next.listing.id { place = unfiltered.place }
            unfiltered = nil
        }
        olderRequests = TimelineScrollPolicy.OlderHistoryRequests()
        table.context.isFiltered = next.listing.id.isResults
        apply(next)
        table.reload(next, at: place)
        updateDayChip()
    }

    // A list that stopped just short of the newest message moves on for an arrival only.
    func scrollUpdate(for next: MacTimelineContent, follows: Bool, distanceFromBottom: CGFloat) -> TimelineScrollPolicy.Update {
        let tail = rows.last?.newest.id
        let arrives = tail != next.rows.last?.newest.id && distanceFromBottom < TimelineScrollPolicy.nearBottomDistance
        return TimelineScrollPolicy.Update(previousTailID: tail, rows: next.rows, wasNearBottom: follows || arrives,
                                           typingChanged: typing != next.typing, typingLeft: typing != nil && next.typing == nil,
                                           canAnimate: false, holdsNewest: next.holdsNewest, pagesOnly: listing.hasNewer)
    }

    func scrolled(byReader: Bool, moving: Bool) {
        // VoiceOver moves the list without a gesture.
        if byReader || !table.adjusting && NSWorkspace.shared.isVoiceOverEnabled {
            requestOlderIfNeeded(byReader: true)
            requestNewerIfNeeded()
        }
        if byReader, isAtNewest { model.openUnread.wentToNewest() }
        if moving || dayChip != nil { updateDayChip() }
    }

    func scrollEnded() { scheduleDayChipIdle() }

    var readerIsScrolling: Bool {
        table.isLiveScrolling || readerMovedAt.map { ContinuousClock.now - $0 < .milliseconds(500) } ?? false
    }

    private func requestOlderIfNeeded(byReader: Bool) {
        guard olderRequests.shouldRequest(oldestID: rows.first?.message.id, distanceFromTop: table.distanceFromTop,
                                                       viewportHeight: table.frameHeight, byReader: byReader) else { return }
        // Never applied from inside this callback: the page comes back from the store in a later turn.
        let asked = listing.id
        Task {
            let more = await model.loadOlderMessages(ofResults: asked.isResults, before: rows.first?.message.id)
            if listing.id == asked { olderRequests.finished(oldestID: rows.first?.message.id, mayBringMore: more) }
        }
    }

    private var isAtNewest: Bool { table.distanceFromBottom < 0.1 && !listing.hasNewer }

    private func requestNewerIfNeeded() {
        guard listing.hasNewer, !loadingNewer,
              table.distanceFromBottom < TimelineScrollPolicy.olderHistoryLead(viewportHeight: table.frameHeight) else { return }
        loadingNewer = true
        Task {
            await model.loadNewerMessages(ofResults: listing.id.isResults, after: rows.last?.newest.id)
            loadingNewer = false
        }
    }

    // Counts as the reader's scroll for paging; no day chip when it only revealed a focused message the chip would
    // cover.
    private func readerMoved(showingDayChip: Bool = true) {
        readerMovedAt = .now
        guard showingDayChip else { return }
        dayChipIdle?.cancel()
        updateDayChip(force: true)
        scheduleDayChipIdle()
    }

    enum KeyScroll { case pageUp, pageDown, top, bottom }

    // Page Up and Page Down keep a line of overlap, so the line at the edge stays in view; Home also asks for older
    // history.
    func scroll(_ key: KeyScroll) {
        let page = max(40, table.frameHeight - 40)
        switch key {
        case .pageUp: table.scroll(by: page)
        case .pageDown: table.scroll(by: -page)
        case .top: table.scrollToOldest()
        case .bottom:
            endJump()
            guard !listing.hasNewer else {
                Task { await model.showNewestMessages(ofResults: listing.id.isResults) }
                return
            }
            model.openUnread.wentToNewest()
            table.scrollToNewest()
        }
        readerMoved()
        if isAtNewest { model.openUnread.wentToNewest() }
        if key == .top || key == .pageUp { requestOlderIfNeeded(byReader: true) } else { requestNewerIfNeeded() }
    }

    // The part of the chat the message is in is loaded first, so a search closes onto it.
    func scrollTo(messageID id: String) { show(.listed(id)) }

    func scrollTo(quotedMessage reference: String) { show(.quoted(reference)) }

    private func show(_ target: TimelineJumpTarget) {
        let byKey = jumpsByKey
        model.openUnread.jump()
        revealing?.cancel()
        revealing = Task {
            let search = TimelineMessageSearch(history: model, chatID: chatID, clock: ContinuousClock())
            let found = await search.load(target)
            guard !Task.isCancelled else { return }
            clearFilter()
            await settle()
            guard !Task.isCancelled else { return }
            defer {
                model.openUnread.landed()
                table.reportSeenAgain()
            }
            guard let id = found, indexByID[id] != nil else { return }
            table.center(id)
            readerMoved()
            highlight(id)
            if case .listed = target { requestKeyboardFocus() }
            setFocused(id, byKey: byKey)
            table.focusVoiceOver(on: id)
        }
    }

    private func settle() async {
        update()
        for _ in 0..<50 where table.isApplying {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func highlight(_ id: String) {
        highlightEnd?.cancel()
        highlightedID = id
        table.highlightChanged()
        highlightEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled, let self else { return }
            self.highlightedID = nil
            self.table.highlightChanged()
        }
    }

    var isFiltered: Bool { searching || starredOnly }

    var searchStatus: String? { filtered(makePresenter()).searchStatus }

    private var searchTerm: String { searching ? query.trimmingCharacters(in: .whitespacesAndNewlines) : "" }

    func filtered(_ presenter: ConversationPresenter) -> ConversationPresenter {
        var presenter = presenter
        presenter.showingSearch = searching
        presenter.searchTerm = searchTerm
        presenter.starredOnly = starredOnly
        return presenter
    }

    func setSearching(_ on: Bool) {
        guard on != searching else { return }
        searching = on
        if !on { query = "" }
        refilter()
    }

    func setQuery(_ text: String) {
        guard searching, text != query else { return }
        let before = searchTerm
        query = text
        if searchTerm != before { refilter() }
    }

    func setStarredOnly(_ on: Bool) {
        guard on != starredOnly else { return }
        starredOnly = on
        refilter()
    }

    // Closing search keeps the starred filter on, as on the iPhone.
    func closeFilter() {
        if searching { setSearching(false) } else { setStarredOnly(false) }
    }

    func clearFilter() {
        guard isFiltered else { return }
        searching = false
        query = ""
        starredOnly = false
        refilter()
    }

    private func refilter() {
        search()
        update()
    }

    private func search() { model.filterTimeline(.init(term: searchTerm, starredOnly: starredOnly), in: chatID) }

    // The row's 2 pt top padding plus the header's 10.
    static let headerTop: CGFloat = 12
    static let chipHeight: CGFloat = 24
    static let chipLine: CGFloat = 8

    private func updateDayChip(force: Bool = false) {
        guard readerIsScrolling || force || dayChip != nil else { return }
        let rows = rows
        let chip = TimelineScrollPolicy.dayChip(rows: table.placedEntries(), dayHeader: { rows[$0].dateHeader },
                                                line: Self.chipLine, headerTop: Self.headerTop, chipHeight: Self.chipHeight)
        guard chip != dayChip else { return }
        if (chip == nil) != (dayChip == nil) { dayChipFade = chip == nil ? 0.15 : 0.2 }
        dayChip = chip
    }

    private func scheduleDayChipIdle() {
        dayChipIdle?.cancel()
        dayChipIdle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, !self.table.isLiveScrolling else { return }
            self.dayChipFade = 0.3
            self.dayChip = nil
        }
    }

    static let focusMargin: CGFloat = 12

    // Tabbing in focuses the newest message in view, so Return acts at once; a click leaves the ring off until an arrow
    // key.
    func keyboardFocusChanged(_ focused: Bool, byKey: Bool) {
        if hasKeyboardFocus != focused { hasKeyboardFocus = focused }
        if focused { focusedByKey = byKey }
        table.focusChanged()
        guard focused, byKey, !table.isOnScreen(focusedID) else { return }
        setFocused(TimelineMessageFocus.step(from: nil, forward: false, ids: messages.map(\.id), placed: table.placedRows(), frameHeight: table.frameHeight))
    }

    private func setFocused(_ id: String?, byKey: Bool = true) {
        guard id != focusedID || byKey != focusedByKey else { return }
        (focusedID, focusedByKey) = (id, byKey)
        table.focusChanged()
    }

    // `id` is a bubble whose text had the keys. Up at the oldest loaded message asks for older history, as a scroll
    // does.
    func moveFocus(forward: Bool, from id: String? = nil) {
        let ids = messages.map(\.id)
        guard let next = TimelineMessageFocus.step(from: id ?? focusedID, forward: forward, ids: ids, placed: table.placedRows(), frameHeight: table.frameHeight) else { return }
        setFocused(next)
        reveal(next)
        readerMoved(showingDayChip: false)
        if forward { requestNewerIfNeeded() } else { requestOlderIfNeeded(byReader: true) }
    }

    func reveal(_ id: String) {
        table.reveal(id, margin: Self.focusMargin)
    }

    func openFocusedMenu() -> Bool {
        guard let focusedID, indexByID[focusedID] != nil else { return false }
        openMenu(for: focusedID)
        return true
    }

    func openMenu(for id: String) {
        setFocused(id)
        reveal(id)
        // Not inside the key's handling: the menu runs its own event loop.
        DispatchQueue.main.async { MainActor.assumeIsolated { self.table.openMenu(for: id) } }
    }

    func requestKeyboardFocus() { table.takeKeyboardFocus() }

    func bubbleTextFocused(_ id: String) {
        setFocused(id, byKey: false)
    }

    #if DEBUG
    static weak var current: MacTimelineController?

    // An unobtrusive run's window is never key, so focus is given directly and reported as Tab would.
    func debugFocusByKey() {
        requestKeyboardFocus()
        keyboardFocusChanged(true, byKey: true)
    }

    // Positive moves towards older messages.
    func debugScroll(by delta: CGFloat) {
        table.scroll(by: delta)
        readerMoved()
    }

    func debugLoadOlder() async {
        _ = await model.loadOlderMessages(ofResults: listing.id.isResults)
    }

    // Drives the table's live-scroll state as the scroll view's notifications would.
    func debugLiveScroll(_ scrolling: Bool) {
        table.debugLiveScroll(scrolling)
    }
    #endif
}

extension MacTimelineController {
    // `next` with the rows it no longer has after its last one; nil when it lacks none.
    private func keepingEnd(_ next: MacTimelineContent) -> MacTimelineContent? {
        guard next.listing.hasNewer, next.listing.id == listing.id, let last = next.rows.last?.message.id, let index = indexByID[last],
              index < rows.count - 1 else { return nil }
        var next = next
        next.rows = next.rows.dropLast() + rows[index...]
        return next
    }

    // The message a load must keep, and what is around it.
    private var readerID: String? {
        guard listing.id.isResults else { return table.readerRow()?.id }
        return if case .row(let id, _)? = unfiltered?.place { id } else { nil }
    }

    func followsNewest(_ follows: Bool) { if !listing.id.isResults { model.timelineFollowsNewest(follows) } }

    func placedAboveNewest(_ distance: CGFloat, follows: Bool) {
        func shows(hasUnread: Bool) -> Bool {
            TimelineScrollPolicy.showsJumpToNewest(distanceFromBottom: distance, viewportHeight: table.frameHeight, hasUnread: hasUnread)
        }
        let far = listing.hasNewer || !follows && shows(hasUnread: false), short = listing.hasNewer || shows(hasUnread: true)
        if far != isFarFromNewest { isFarFromNewest = far }
        if short != isShortOfNewest { isShortOfNewest = short }
    }

    // Read only by the jump button, as it changes with every message read.
    var unreadCount: Int {
        let presenter = filtered(makePresenter())
        return presenter.showsWholeChat ? presenter.unreadCount : 0
    }

    var showsJumpToNewest: Bool { isFarFromNewest || isShortOfNewest && unreadCount > 0 }

    private func endJump() {
        revealing?.cancel()
        model.openUnread.landed()
    }

    func jump() {
        endJump()
        guard TimelineScrollPolicy.jumpTarget(unreadTop: table.unreadTop, visibleHeight: table.frameHeight) == .unread else { return scroll(.bottom) }
        table.scrollToUnread()
        // The day chip would cover the divider.
        readerMoved(showingDayChip: false)
    }

    func seen(_ id: String) -> Bool {
        guard !listing.id.isResults, let top = table.placedEntries().first?.index,
              model.openUnread.reads(unlessAbove: { indexByID[$0].map { $0 < top } ?? true }) else { return false }
        model.messageSeen(id)
        return true
    }
}

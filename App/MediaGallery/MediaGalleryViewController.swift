import MessageStore
import SwiftUI
import UIKit

// A chat's photos and videos, one page each, oldest on the left. `MediaGalleryZoom` opens it from the tapped item's view
// and closes it into the view of the item shown then, also by a drag on a photo at its smallest zoom or on a video
// outside its controls.
@MainActor
final class MediaGalleryViewController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, MediaGalleryPageHost,
    MediaGalleryZoomHost {
    private enum Step { case older, newer }

    private let model: AppModel
    private let chatID: String
    private let accountID: String
    private let pager: MediaGalleryPager
    private let opening: ChatLibraryItem?
    private let sourceView: (String) -> UIView?
    // Called once the gallery has gone, however it was closed.
    var onClose: (() -> Void)?
    private let pages = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 16])
    private let chrome = MediaGalleryChrome()
    private let zoom = MediaGalleryZoom()
    private lazy var topBar = UIHostingController(rootView: MediaGalleryTopBar(chrome: chrome))
    private lazy var bottomBar = UIHostingController(rootView: MediaGalleryBottomBar(chrome: chrome))
    private lazy var strip = MediaGalleryStrip(model: model)
    private var observation: GalleryObservation?
    private var loaded = false
    // What the page controller may hold as the current page's neighbours; it is told again when they change.
    private var neighbours: (older: String?, newer: String?) = (nil, nil)
    private var paging = false
    private var neighboursChanged = false
    private var closesOnceShown = false

    init(model: AppModel, chatID: String, messageID: String, opening: ChatLibraryItem?, sourceView: @escaping (String) -> UIView?) {
        self.model = model
        self.chatID = chatID
        accountID = model.accountID
        self.opening = opening
        self.sourceView = sourceView
        pager = MediaGalleryPager(library: model.chatMediaLibrary(chatID: chatID, kind: .media), source: model, showing: messageID)
        super.init(nibName: nil, bundle: nil)
        modalPresentationCapturesStatusBarAppearance = true
        modalPresentationStyle = .overFullScreen
        zoom.host = self
        transitioningDelegate = zoom
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // Reads the window around the opening item before the gallery is shown; false when it cannot be.
    func load() async -> Bool {
        let change = await pager.open()
        loaded = true
        return change != .close && pager.current != nil && model.accountID == accountID
    }

    private var currentPage: MediaGalleryPage? { pages.viewControllers?.first as? MediaGalleryPage }

    override var prefersStatusBarHidden: Bool { !chrome.visible }
    override var prefersHomeIndicatorAutoHidden: Bool { !chrome.visible }
    override var canBecomeFirstResponder: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        view.accessibilityViewIsModal = true
        pages.dataSource = self
        pages.delegate = self
        pages.view.backgroundColor = .clear
        addChild(pages)
        pages.view.frame = view.bounds
        pages.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pages.view)
        pages.didMove(toParent: self)
        installBars()
        chrome.close = { [weak self] in self?.close() }
        chrome.share = { [weak self] anchor in self?.share(from: anchor) }
        strip.onSelect = { [weak self] id in self?.jump(to: id) }
        view.addGestureRecognizer(zoom.pan)
        let voiceOver = UIAccessibility.voiceOverStatusDidChangeNotification
        NotificationCenter.default.addObserver(self, selector: #selector(voiceOverChanged), name: voiceOver, object: nil)
        if let first = pager.current ?? opening {
            pages.setViewControllers([page(for: first)], direction: .forward, animated: false)
            didShowPage(announce: false)
        }
        observation = GalleryObservation(read: { [weak self] in
            guard let self else { return }
            _ = model.accountID
            _ = pager.library.items
        }, changed: { [weak self] in
            guard let self else { return }
            apply(pager.sync())
        })
        guard !loaded else { return }
        Task { [weak self] in
            guard let self else { return }
            let change = await pager.open()
            loaded = true
            apply(change)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
        if closesOnceShown { close(animated: model.accountID == accountID) }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        onClose?()
        onClose = nil
    }

    func showClosingProgress(_ progress: CGFloat) {
        let controls = chrome.visible ? max(0, 1 - progress * 2) : 0
        topBar.view.alpha = controls
        bottomBar.view.alpha = controls
        strip.alpha = controls
        view.backgroundColor = background.withAlphaComponent(1 - progress)
    }

    private var background: UIColor { chrome.visible ? .systemBackground : .black }

    private func installBars() {
        topBar.sizingOptions = .intrinsicContentSize
        topBar.safeAreaRegions = []
        bottomBar.sizingOptions = .intrinsicContentSize
        bottomBar.safeAreaRegions = []
        for bar in [topBar, bottomBar] as [UIViewController] {
            bar.view.backgroundColor = .clear
            bar.view.translatesAutoresizingMaskIntoConstraints = false
            addChild(bar)
            view.addSubview(bar.view)
            bar.didMove(toParent: self)
            NSLayoutConstraint.activate([
                bar.view.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
                bar.view.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            ])
        }
        strip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(strip)
        NSLayoutConstraint.activate([
            topBar.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            bottomBar.view.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            strip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: bottomBar.view.topAnchor, constant: -2),
            strip.heightAnchor.constraint(equalToConstant: MediaGalleryStrip.height),
        ])
    }

    var zoomedView: UIView? { currentPage?.view }
    var zoomedMediaRect: CGRect? {
        guard let page = currentPage else { return nil }
        let transform = page.view.transform
        page.view.transform = .identity
        defer { page.view.transform = transform }
        return page.displayedMediaRect(in: view)
    }
    var zoomSource: UIView? { sourceView(pager.currentID) }
    var zoomedContainer: UIView? { pages.viewIfLoaded }

    func dragMayBegin(at point: CGPoint) -> Bool {
        guard !paging, let page = currentPage, page.allowsDismiss else { return false }
        // A drag on the scrubber moves the video, not the gallery, and one on the strip scrolls the strip.
        guard chrome.visible else { return true }
        return !(chrome.video != nil && bottomBar.view.frame.contains(point)) && !(!strip.isHidden && strip.frame.contains(point))
    }

    private func page(for item: ChatLibraryItem) -> MediaGalleryPage { MediaGalleryPage.make(item, model: model, host: self) }

    func pageViewController(_ controller: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let shown = viewController as? MediaGalleryPage, let item = pager.item(before: shown.item.id) else { return nil }
        return page(for: item)
    }

    func pageViewController(_ controller: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let shown = viewController as? MediaGalleryPage, let item = pager.item(after: shown.item.id) else { return nil }
        return page(for: item)
    }

    func pageViewController(_ controller: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
        paging = true
    }

    func pageViewController(_ controller: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController],
                            transitionCompleted completed: Bool) {
        paging = false
        if completed { didShowPage() }
        if neighboursChanged { reloadNeighbours() }
    }

    // The strip's item, shown at once. VoiceOver stays on the strip, which reads the new position itself.
    private func jump(to id: String) {
        guard !paging, let shown = currentPage, shown.item.id != id, let from = pager.index(of: shown.item.id), let to = pager.index(of: id) else {
            return updateChrome()
        }
        pages.setViewControllers([page(for: pager.items[to])], direction: to > from ? .forward : .reverse, animated: false)
        didShowPage(announce: false)
    }

    private func didShowPage(announce: Bool = true) {
        guard let page = currentPage else { return }
        pager.show(page.item.id)
        neighbours = (pager.item(before: page.item.id)?.id, pager.item(after: page.item.id)?.id)
        updateChrome()
        // The previous page's element is gone: VoiceOver moves to the new one and reads it.
        if announce { UIAccessibility.post(notification: .layoutChanged, argument: page.accessibleView) }
        guard loaded else { return }
        Task { [weak self] in
            guard let self else { return }
            apply(await pager.prefetch())
        }
    }

    private func apply(_ change: MediaGalleryPager.Change) {
        switch change {
        case .none: return
        case .close: return close(animated: model.accountID == accountID)
        case .items: reloadNeighbours()
        case .moved:
            guard let item = pager.current else { return }
            pages.setViewControllers([page(for: item)], direction: .forward, animated: false)
            didShowPage()
        }
        updateChrome()
    }

    // The page controller keeps the pages either side; inserted or removed neighbours replace them.
    private func reloadNeighbours() {
        guard let page = currentPage else { return }
        let fresh = (older: pager.item(before: page.item.id)?.id, newer: pager.item(after: page.item.id)?.id)
        guard fresh != neighbours else { return }
        guard !paging else {
            neighboursChanged = true
            return
        }
        neighboursChanged = false
        neighbours = fresh
        pages.setViewControllers([page], direction: .forward, animated: false)
    }

    private func step(_ step: Step) {
        guard let shown = currentPage, !paging,
              let item = step == .newer ? pager.item(after: shown.item.id) : pager.item(before: shown.item.id) else { return }
        pages.setViewControllers([page(for: item)], direction: step == .newer ? .forward : .reverse, animated: !UIAccessibility.isReduceMotionEnabled)
        didShowPage()
    }


    private func updateChrome() {
        guard let page = currentPage else { return }
        let item = page.item
        chrome.caption = item.caption.trimmingCharacters(in: .whitespacesAndNewlines)
        chrome.byline = "\(sender(of: item)) · \(item.sentAt.formatted(date: .abbreviated, time: .shortened))"
        chrome.file = page.file
        chrome.isVideo = page.isVideo
        chrome.video = page.video
        page.accessibleView.accessibilityLabel = accessibilityLabel(for: page)
        strip.show(pager.items, current: item.id, animated: viewIfLoaded?.window != nil)
        strip.accessibilityValue = pager.position(of: item.id).map { "\($0.number) of \($0.count)" }
            ?? "\(page.isVideo ? "Video" : "Photo"), \(item.sentAt.formatted(date: .abbreviated, time: .shortened))"
    }

    // As the timeline names authors: "You", a group member by their nickname, otherwise the chat's name.
    private func sender(of item: ChatLibraryItem) -> String {
        if item.isOutgoing { return "You" }
        return model.isGroup(chatID) ? item.senderID : model.chatName(for: chatID)
    }

    private func accessibilityLabel(for page: MediaGalleryPage) -> String {
        let item = page.item
        var parts = [page.isVideo ? "Video" : "Photo"]
        if let duration = page.durationLabel { parts.append(duration) }
        if let position = pager.position(of: item.id) { parts.append("\(position.number) of \(position.count)") }
        parts.append(sender(of: item))
        parts.append(item.sentAt.formatted(date: .abbreviated, time: .shortened))
        if page.file == nil { parts.append("not downloaded") }
        return parts.joined(separator: ", ")
    }

    private func setChrome(visible: Bool) {
        guard chrome.visible != visible else { return }
        chrome.visible = visible
        let animations = { [self] in
            showClosingProgress(0)
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
        if UIAccessibility.isReduceMotionEnabled { animations() } else { UIView.animate(withDuration: 0.2, animations: animations) }
        topBar.view.isUserInteractionEnabled = visible
        bottomBar.view.isUserInteractionEnabled = visible
        strip.isUserInteractionEnabled = visible
        strip.accessibilityElementsHidden = !visible
    }

    // With VoiceOver on, the controls stay: a hidden control cannot be reached.
    @objc private func voiceOverChanged() {
        if UIAccessibility.isVoiceOverRunning { setChrome(visible: true) }
    }

    private func share(from anchor: UIView?) {
        guard let file = chrome.file, presentedViewController == nil else { return }
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = anchor ?? topBar.view
        present(sheet, animated: true)
    }

    // A close asked for while the gallery opens waits until it has.
    private func close(animated: Bool = true) {
        guard !isBeingPresented else {
            closesOnceShown = true
            return
        }
        guard !isBeingDismissed, presentingViewController != nil else { return }
        observation?.cancel()
        dismiss(animated: animated)
    }


    func pageTapped() {
        guard !UIAccessibility.isVoiceOverRunning else { return }
        setChrome(visible: !chrome.visible)
    }

    func pageChanged(_ page: MediaGalleryPage) {
        if page === currentPage { updateChrome() }
    }

    func pageAccessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool { accessibilityScroll(direction) }


    override var keyCommands: [UIKeyCommand]? {
        let rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let commands = [
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: rightToLeft ? #selector(showNewer) : #selector(showOlder)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: rightToLeft ? #selector(showOlder) : #selector(showNewer)),
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(togglePlayback)),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(closeFromKeyboard)),
            UIKeyCommand(title: "Close", action: #selector(closeFromKeyboard), input: "w", modifierFlags: .command),
        ]
        for command in commands { command.wantsPriorityOverSystemBehavior = true }
        return commands
    }

    @objc private func showOlder() { step(.older) }
    @objc private func showNewer() { step(.newer) }
    @objc private func togglePlayback() { currentPage?.togglePlayback() }
    @objc private func closeFromKeyboard() { close() }

    // A three-finger swipe left brings in the page on the right.
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        let rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let target: Step
        switch direction {
        case .left: target = rightToLeft ? .older : .newer
        case .right: target = rightToLeft ? .newer : .older
        default: return false
        }
        guard let shown = currentPage, (target == .newer ? pager.item(after: shown.item.id) : pager.item(before: shown.item.id)) != nil else { return false }
        step(target)
        return true
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }
}

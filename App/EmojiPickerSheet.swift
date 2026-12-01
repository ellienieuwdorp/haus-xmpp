import UIKit
import XMPPProtocol

// The reaction strip's More sheet, and the quick reactions editor's picker. It calls `react` with the pick once it has
// gone, recording it as a recent unless it picks a quick reaction; dismissed without a pick, it calls `cancel`.
final class EmojiPickerSheet: UIViewController {
    private static let cell: CGFloat = 38
    private static let spacing: CGFloat = 10
    private static let margin: CGFloat = 16
    private static let recentRows = 3

    var cancel: () -> Void = {}
    private let react: (String) -> Void
    private let onMessage: [EmojiCatalog.Entry]
    private let selected: Set<String>
    private let picksQuickReaction: Bool
    private let searchBar = UISearchBar()
    private let editButton = UIButton(configuration: .plain())
    private let searchArea = UIView()
    private lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())
    private lazy var bar = EmojiCategoryBar { [weak self] in self?.jump(to: $0) }
    private let barArea = PassThroughView()
    private let emptyLabel = UILabel()
    private var dataSource: UICollectionViewDiffableDataSource<EmojiPickerSection, EmojiPickerItem>?
    private var categories: [(EmojiCatalog.Category, [EmojiCatalog.Entry])] = []
    private var query = ""
    private var columns = 0
    private var chosen = false
    // Set by a toolbar jump that cannot bring its header to the top; cleared when the user scrolls.
    private var jumpedTo: EmojiPickerSection?
    private var popover: EmojiSkinTonePopover?
    private var pressMoved = false
    private var pressStart = CGPoint.zero
    private var toneCache: [String: [EmojiCatalog.Entry]] = [:]
    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }

    init(onMessage: [String], selected: Set<String>, picksQuickReaction: Bool = false, react: @escaping (String) -> Void) {
        var seen = Set<String>()
        self.onMessage = onMessage.filter { seen.insert($0).inserted }.map(Self.entry(for:))
        self.selected = selected
        self.picksQuickReaction = picksQuickReaction
        self.react = react
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
        if let sheet = sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.delegate = self
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "emojiPickerSheet"
        categories = EmojiCatalog.Category.allCases.map { category in
            (category, Self.unique(EmojiCatalog.entries(in: category)).map(Self.preferred))
        }
        buildGrid()
        buildSearch()
        buildBar()
        emptyLabel.text = "No emoji found"
        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.adjustsFontForContentSizeCategory = true
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(emptyLabel, aboveSubview: collectionView)
        NSLayoutConstraint.activate([
            emptyLabel.topAnchor.constraint(equalTo: searchArea.bottomAnchor, constant: 32),
            emptyLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Self.margin),
            emptyLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Self.margin),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The message menu below is a window subview, not a presenter UIKit would hide from VoiceOver.
        presentationController?.containerView?.accessibilityViewIsModal = true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let top = searchArea.frame.maxY
        let bottom = max(0, view.bounds.height - barArea.frame.minY)
        let insets = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        if collectionView.contentInset != insets {
            collectionView.contentInset = insets
            collectionView.verticalScrollIndicatorInsets = insets
        }
        // A jump made at the medium detent can sit past the end once the sheet grows.
        let end = max(-insets.top, collectionView.contentSize.height + insets.bottom - collectionView.bounds.height)
        if collectionView.contentOffset.y > end, !collectionView.isTracking { collectionView.contentOffset.y = end }
        let fitting = Self.columns(for: collectionView.bounds.width)
        if fitting != columns {
            columns = fitting
            applySnapshot()
        }
    }

    private func buildGrid() {
        collectionView.backgroundColor = .clear
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.keyboardDismissMode = .onDrag
        collectionView.alwaysBounceVertical = true
        collectionView.delegate = self
        collectionView.frame = view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.accessibilityIdentifier = "emojiPickerGrid"
        // Emoji under the search field would show through it; a soft edge leaves them legible there.
        collectionView.topEdgeEffect.style = .hard
        view.addSubview(collectionView)
        let cells = UICollectionView.CellRegistration<EmojiCell, EmojiPickerItem> { [weak self] cell, _, item in
            cell.configure(item.entry, selected: self?.selected.contains(item.entry.emoji) ?? false)
            cell.toneActions = Self.mayTakeTone(item.entry.emoji) ? { [weak self] in self?.toneActions(for: item.entry) ?? [] } : nil
        }
        let headers = UICollectionView.SupplementaryRegistration<EmojiSectionHeader>(elementKind: UICollectionView.elementKindSectionHeader) {
            [weak self] header, _, indexPath in
            header.label.text = self?.dataSource?.sectionIdentifier(for: indexPath.section)?.title
        }
        let dataSource = UICollectionViewDiffableDataSource<EmojiPickerSection, EmojiPickerItem>(collectionView: collectionView) { view, path, item in
            view.dequeueConfiguredReusableCell(using: cells, for: path, item: item)
        }
        dataSource.supplementaryViewProvider = { view, _, path in view.dequeueConfiguredReusableSupplementary(using: headers, for: path) }
        self.dataSource = dataSource
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.35
        collectionView.addGestureRecognizer(press)
    }

    private func buildSearch() {
        searchBar.searchBarStyle = .minimal
        searchBar.placeholder = "Search emoji"
        searchBar.autocorrectionType = .no
        searchBar.returnKeyType = .done
        searchBar.delegate = self
        searchBar.searchTextField.accessibilityIdentifier = "emojiPickerSearch"
        searchBar.translatesAutoresizingMaskIntoConstraints = false
        searchArea.translatesAutoresizingMaskIntoConstraints = false
        searchArea.addSubview(searchBar)
        view.addSubview(searchArea)
        let edge = UIScrollEdgeElementContainerInteraction()
        edge.scrollView = collectionView
        edge.edge = .top
        searchArea.addInteraction(edge)
        NSLayoutConstraint.activate([
            searchArea.topAnchor.constraint(equalTo: view.topAnchor),
            searchArea.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            searchArea.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            searchBar.topAnchor.constraint(equalTo: searchArea.topAnchor, constant: 14),
            searchBar.leadingAnchor.constraint(equalTo: searchArea.leadingAnchor, constant: Self.margin - 8),
            searchBar.bottomAnchor.constraint(equalTo: searchArea.bottomAnchor),
        ])
        guard !picksQuickReaction else {
            searchBar.trailingAnchor.constraint(equalTo: searchArea.trailingAnchor, constant: 8 - Self.margin).isActive = true
            return
        }
        buildEditButton()
    }

    // The minimal search bar insets its field 8 points and the 44-point button centres its glyph, so both edges line up
    // with the grid's margins.
    private func buildEditButton() {
        editButton.configuration?.image = UIImage(systemName: "gearshape", withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .regular))
        editButton.configuration?.baseForegroundColor = .secondaryLabel
        editButton.configuration?.contentInsets = .zero
        editButton.addAction(UIAction { [weak self] _ in self?.editQuickReactions() }, for: .primaryActionTriggered)
        editButton.accessibilityLabel = "Edit quick reactions"
        editButton.accessibilityIdentifier = "editQuickReactions"
        editButton.translatesAutoresizingMaskIntoConstraints = false
        searchArea.addSubview(editButton)
        NSLayoutConstraint.activate([
            editButton.widthAnchor.constraint(equalToConstant: 44),
            editButton.heightAnchor.constraint(equalToConstant: 44),
            editButton.centerYAnchor.constraint(equalTo: searchBar.searchTextField.centerYAnchor),
            editButton.trailingAnchor.constraint(equalTo: searchArea.trailingAnchor, constant: 11 - Self.margin),
            searchBar.trailingAnchor.constraint(equalTo: editButton.leadingAnchor, constant: 4),
        ])
    }

    private func editQuickReactions() {
        searchBar.resignFirstResponder()
        present(QuickReactionsEditor.inNavigation(), animated: true)
    }

    private func buildBar() {
        barArea.translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        barArea.addSubview(bar)
        view.addSubview(barArea)
        let edge = UIScrollEdgeElementContainerInteraction()
        edge.scrollView = collectionView
        edge.edge = .bottom
        barArea.addInteraction(edge)
        let fits = bar.widthAnchor.constraint(lessThanOrEqualTo: barArea.widthAnchor, constant: -Self.margin)
        NSLayoutConstraint.activate([
            barArea.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            barArea.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            barArea.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            bar.topAnchor.constraint(equalTo: barArea.topAnchor, constant: 8),
            bar.bottomAnchor.constraint(equalTo: barArea.bottomAnchor, constant: -8),
            bar.centerXAnchor.constraint(equalTo: barArea.centerXAnchor),
            fits,
        ])
        bar.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private func makeLayout() -> UICollectionViewCompositionalLayout {
        UICollectionViewCompositionalLayout { [weak self] index, environment in
            let width = environment.container.effectiveContentSize.width - 2 * Self.margin
            let columns = Self.columns(for: environment.container.effectiveContentSize.width)
            let side = floor((width - CGFloat(columns - 1) * Self.spacing) / CGFloat(columns))
            let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(widthDimension: .absolute(side), heightDimension: .absolute(side)))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1),
                                                                                              heightDimension: .absolute(side)),
                                                           repeatingSubitem: item, count: columns)
            group.interItemSpacing = .fixed(Self.spacing)
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = Self.spacing
            section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: Self.margin, bottom: Self.spacing, trailing: Self.margin)
            if self?.dataSource?.sectionIdentifier(for: index) != .results {
                let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(36))
                section.boundarySupplementaryItems = [
                    NSCollectionLayoutBoundarySupplementaryItem(layoutSize: size, elementKind: UICollectionView.elementKindSectionHeader, alignment: .top),
                ]
            }
            return section
        }
    }

    private static func columns(for width: CGFloat) -> Int {
        max(1, Int((width - 2 * margin + spacing) / (cell + spacing)))
    }

    private func applySnapshot() {
        guard let dataSource, columns > 0 else { return }
        var snapshot = NSDiffableDataSourceSnapshot<EmojiPickerSection, EmojiPickerItem>()
        var results: [EmojiCatalog.Entry] = []
        let recents = Self.unique(ReactionEmojiMemory.recents().map(Self.entry(for:))).prefix(Self.recentRows * columns)
        let sections = ([(EmojiPickerSection.onMessage, onMessage), (.recents, Array(recents))] + categories.map { (.category($0.0), $0.1) })
            .filter { !$0.1.isEmpty }
        if query.isEmpty {
            for (section, entries) in sections {
                snapshot.appendSections([section])
                snapshot.appendItems(entries.map { EmojiPickerItem(section: section, entry: $0) }, toSection: section)
            }
        } else {
            results = Self.unique(EmojiCatalog.search(query))
            snapshot.appendSections([.results])
            snapshot.appendItems(results.map { EmojiPickerItem(section: .results, entry: $0) }, toSection: .results)
        }
        dataSource.applySnapshotUsingReloadData(snapshot)
        emptyLabel.isHidden = query.isEmpty || !results.isEmpty
        // The toolbar keeps the browsing sections during a search: a tap there leaves the search.
        bar.setSections(sections.map(\.0))
        updateCurrentSection()
    }

    private func jump(to section: EmojiPickerSection) {
        if !query.isEmpty {
            searchBar.text = ""
            query = ""
            applySnapshot()
        }
        searchBar.resignFirstResponder()
        guard let index = dataSource?.snapshot().indexOfSection(section) else { return }
        collectionView.layoutIfNeeded()
        let path = IndexPath(item: 0, section: index)
        // The first button also stands for the sections above it, so it goes to the top.
        if section == bar.sections.first {
            collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: false)
        } else if let header = collectionView.layoutAttributesForSupplementaryElement(ofKind: UICollectionView.elementKindSectionHeader, at: path) {
            collectionView.setContentOffset(CGPoint(x: 0, y: header.frame.minY - collectionView.contentInset.top), animated: false)
        }
        jumpedTo = section
        bar.highlight(section)
        expand()
    }

    private func expand() {
        guard let sheet = sheetPresentationController, sheet.selectedDetentIdentifier != .large else { return }
        if reduceMotion {
            sheet.selectedDetentIdentifier = .large
        } else {
            sheet.animateChanges { sheet.selectedDetentIdentifier = .large }
        }
    }

    // The last section whose header has reached the top of the grid.
    private func updateCurrentSection() {
        guard query.isEmpty, let sections = dataSource?.snapshot().sectionIdentifiers else { bar.highlight(nil); return }
        if let jumpedTo {
            bar.highlight(jumpedTo)
            return
        }
        let line = collectionView.contentOffset.y + collectionView.contentInset.top + 1
        var current: EmojiPickerSection?
        for (index, section) in sections.enumerated() {
            let path = IndexPath(item: 0, section: index)
            guard let header = collectionView.layoutAttributesForSupplementaryElement(ofKind: UICollectionView.elementKindSectionHeader, at: path),
                  header.frame.minY <= line else { break }
            current = section
        }
        bar.highlight(current ?? sections.first)
    }

    private func choose(_ emoji: String) {
        guard !chosen else { return }
        chosen = true
        UIImpactFeedbackGenerator(style: .light, view: view).impactOccurred()
        if !picksQuickReaction { ReactionEmojiMemory.record(emoji) }
        view.isUserInteractionEnabled = false
        dismiss(animated: true) { [react] in react(emoji) }
    }

    fileprivate static func entry(for emoji: String) -> EmojiCatalog.Entry {
        EmojiCatalog.search(emoji).first { $0.emoji == emoji } ?? EmojiCatalog.Entry(emoji: emoji, name: TimelineReaction.name(for: emoji))
    }

    private static func unique(_ entries: [EmojiCatalog.Entry]) -> [EmojiCatalog.Entry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.emoji).inserted }
    }

    // A cheap filter before the catalogue's tone lookup: only an emoji modifier base takes a skin tone.
    fileprivate static func mayTakeTone(_ emoji: String) -> Bool {
        emoji.unicodeScalars.contains { $0.properties.isEmojiModifierBase }
    }

    private static func preferred(_ entry: EmojiCatalog.Entry) -> EmojiCatalog.Entry {
        guard mayTakeTone(entry.emoji), let toned = ReactionEmojiMemory.preferredTone(for: entry.emoji) else { return entry }
        return Self.entry(for: toned)
    }
}

extension EmojiPickerSheet: UICollectionViewDelegate, UISearchBarDelegate, UISheetPresentationControllerDelegate {
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let item = dataSource?.itemIdentifier(for: indexPath) else { return }
        choose(item.entry.emoji)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        jumpedTo = nil
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateCurrentSection()
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        let trimmed = searchText.trimmingCharacters(in: .whitespaces)
        guard trimmed != query else { return }
        query = trimmed
        jumpedTo = nil
        applySnapshot()
        collectionView.setContentOffset(CGPoint(x: 0, y: -collectionView.contentInset.top), animated: false)
    }

    func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
        expand()
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard !chosen else { return }
        cancel()
    }
}

// Long-pressing an emoji that takes a skin tone opens its tones above it; VoiceOver offers them as actions instead.
extension EmojiPickerSheet {
    private func tones(of entry: EmojiCatalog.Entry) -> [EmojiCatalog.Entry] {
        let base = EmojiCatalog.base(of: entry.emoji)
        if let cached = toneCache[base] { return cached }
        let tones = EmojiCatalog.skinTones(of: base)
        let options = tones.isEmpty ? [] : [Self.entry(for: base)] + tones
        toneCache[base] = options
        return options
    }

    fileprivate func toneActions(for entry: EmojiCatalog.Entry) -> [UIAccessibilityCustomAction] {
        tones(of: entry).map { option in
            UIAccessibilityCustomAction(name: option.name) { [weak self] _ in
                self?.chooseTone(option)
                return true
            }
        }
    }

    private func chooseTone(_ option: EmojiCatalog.Entry) {
        ReactionEmojiMemory.setPreferredTone(option.emoji, for: EmojiCatalog.base(of: option.emoji))
        choose(option.emoji)
    }

    @objc fileprivate func pressed(_ press: UILongPressGestureRecognizer) {
        let point = press.location(in: view)
        switch press.state {
        case .began:
            guard popover == nil, let path = collectionView.indexPathForItem(at: press.location(in: collectionView)),
                  let item = dataSource?.itemIdentifier(for: path), Self.mayTakeTone(item.entry.emoji),
                  let cell = collectionView.cellForItem(at: path) else { return }
            let options = tones(of: item.entry)
            guard !options.isEmpty else { return }
            searchBar.resignFirstResponder()
            UIImpactFeedbackGenerator(style: .light, view: view).impactOccurred()
            let popover = EmojiSkinTonePopover(options: options, frame: view.bounds,
                                               choose: { [weak self] in self?.chooseTone($0) },
                                               close: { [weak self] in self?.closeTones() })
            popover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(popover)
            popover.show(above: cell.convert(cell.bounds, to: view), reduceMotion: reduceMotion)
            self.popover = popover
            pressStart = point
            pressMoved = false
        case .changed:
            guard let popover else { return }
            if hypot(point.x - pressStart.x, point.y - pressStart.y) > 8 { pressMoved = true }
            if pressMoved { popover.track(point) }
        case .ended:
            // A press released where it began leaves the tones open to tap.
            if pressMoved { popover?.release() }
        case .cancelled, .failed:
            if pressMoved { closeTones() }
        default:
            break
        }
    }

    private func closeTones() {
        guard let popover else { return }
        self.popover = nil
        if reduceMotion {
            popover.removeFromSuperview()
            return
        }
        UIView.animate(withDuration: 0.15, animations: { popover.alpha = 0 }, completion: { _ in popover.removeFromSuperview() })
    }
}

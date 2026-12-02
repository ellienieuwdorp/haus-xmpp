import MessageStore
import UIKit

// The chat's media as a row of small tiles above the bottom bar, one per page in the same order. The row scrolls to the
// page shown; scrolling the row shows the item at its centre, and a tap anywhere shows the nearest tile's item.
// VoiceOver reads the row as one adjustable element whose increment and decrement page the gallery.
@MainActor
final class MediaGalleryStrip: UIView, UICollectionViewDataSource, UICollectionViewDelegate {
    static let height: CGFloat = 50

    private let model: AppModel
    private let layout = MediaGalleryStripLayout()
    private let collection: UICollectionView
    private(set) var items: [ChatLibraryItem] = []
    private var currentID: String?
    // The item the row last asked for while the person moves it.
    private var requestedID: String?
    private var dragging = false
    private var laidOutWidth: CGFloat = 0
    // The id of the item the person moved or tapped the row to.
    var onSelect: (String) -> Void = { _ in }

    init(model: AppModel) {
        self.model = model
        collection = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)
        collection.backgroundColor = .clear
        collection.showsHorizontalScrollIndicator = false
        collection.contentInsetAdjustmentBehavior = .never
        collection.decelerationRate = .fast
        collection.scrollsToTop = false
        collection.dataSource = self
        collection.delegate = self
        collection.register(MediaGalleryStripCell.self, forCellWithReuseIdentifier: MediaGalleryStripCell.reuse)
        collection.frame = bounds
        collection.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(collection)
        collection.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        isAccessibilityElement = true
        accessibilityLabel = "Media"
        accessibilityTraits = .adjustable
        accessibilityIdentifier = "mediaGallery.strip"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // The pager's items and the one it shows. A row the person is moving keeps the tile at its centre where it is.
    func show(_ items: [ChatLibraryItem], current: String, animated: Bool) {
        if items != self.items {
            let held = dragging ? centredItem : nil
            self.items = items
            collection.reloadData()
            layout.invalidateLayout()
            collection.layoutIfNeeded()
            if let held, let index = items.firstIndex(where: { $0.id == held.id }) {
                collection.contentOffset.x = layout.offset(at: CGFloat(index) + held.fraction)
            }
        }
        isHidden = items.count < 2
        currentID = current
        guard !dragging else { return }
        requestedID = nil
        scrollToCurrent(animated: animated)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width != laidOutWidth else { return }
        laidOutWidth = bounds.width
        layout.invalidateLayout()
        collection.layoutIfNeeded()
        scrollToCurrent(animated: false)
    }

    private func scrollToCurrent(animated: Bool) {
        guard let currentID, let index = items.firstIndex(where: { $0.id == currentID }), bounds.width > 0 else { return }
        let target = CGPoint(x: layout.offset(at: CGFloat(index)), y: 0)
        guard abs(collection.contentOffset.x - target.x) > 0.5 else { return }
        collection.setContentOffset(target, animated: animated && !UIAccessibility.isReduceMotionEnabled)
    }

    // The item nearest the row's centre, and how far past it the centre is, in tiles.
    private var centredItem: (id: String, fraction: CGFloat)? {
        guard !items.isEmpty else { return nil }
        let position = layout.position(at: collection.contentOffset.x)
        let index = min(items.count - 1, max(0, Int(position.rounded())))
        return (items[index].id, position - CGFloat(index))
    }

    private func select(_ id: String) {
        guard id != requestedID ?? currentID else { return }
        requestedID = id
        onSelect(id)
    }

    // The tile whose centre is nearest the tap: every point of the row belongs to one.
    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let x = tap.location(in: collection).x
        let nearest = collection.indexPathsForVisibleItems.compactMap { path in
            collection.layoutAttributesForItem(at: path).map { (path.item, abs($0.center.x - x)) }
        }.min { $0.1 < $1.1 }
        guard let index = nearest?.0, items.indices.contains(index) else { return }
        let id = items[index].id
        // A tap that stops the row mid-glide ends the scroll without a deceleration callback.
        dragging = false
        requestedID = nil
        if id != currentID { onSelect(id) }
        scrollToCurrent(animated: true)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { dragging = true }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard dragging, let centred = centredItem else { return }
        select(centred.id)
    }

    // Comes to rest on a tile.
    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard !items.isEmpty else { return }
        let position = min(CGFloat(items.count - 1), max(0, layout.position(at: targetContentOffset.pointee.x).rounded()))
        targetContentOffset.pointee.x = layout.offset(at: position)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settle() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

    // A row the gallery could not follow goes back to the item shown.
    private func settle() {
        dragging = false
        requestedID = nil
        scrollToCurrent(animated: true)
    }

    override func accessibilityIncrement() { step(by: 1) }
    override func accessibilityDecrement() { step(by: -1) }

    private func step(by offset: Int) {
        guard let currentID, let index = items.firstIndex(where: { $0.id == currentID }), items.indices.contains(index + offset) else { return }
        onSelect(items[index + offset].id)
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: MediaGalleryStripCell.reuse, for: indexPath)
        (cell as? MediaGalleryStripCell)?.show(items[indexPath.item], model: model)
        return cell
    }

    // As the overview grid does: a tile on screen counts as shown for the timeline's download policy.
    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard items.indices.contains(indexPath.item) else { return }
        let item = items[indexPath.item]
        model.libraryItemsShown([item], in: item.message.chatID)
    }
}

// Tiles on a fixed pitch. The tile nearest the row's centre widens, and those after it move aside by as much, in
// proportion to how near the centre it is, so the row changes smoothly as it scrolls; an offset of `index * pitch`
// centres a tile. Positions are reckoned from the leading end and mirrored for right-to-left.
final class MediaGalleryStripLayout: UICollectionViewLayout {
    static let side: CGFloat = 42
    static let gap: CGFloat = 2
    static let widening: CGFloat = 14
    static var pitch: CGFloat { side + gap }

    // The tile at `index`, horizontally, with the row's centre at `position` tiles from the first.
    static func span(of index: Int, at position: CGFloat, count: Int, width: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let centre = min(CGFloat(max(0, count - 1)), max(0, position))
        let first = Int(centre.rounded(.down)), fraction = centre - CGFloat(first)
        let widened = { (tile: Int) in tile == first ? widening * (1 - fraction) : tile == first + 1 ? widening * fraction : 0 }
        let before = (index > first ? widened(first) : 0) + (index > first + 1 ? widened(first + 1) : 0)
        return (inset(width) + CGFloat(index) * pitch + before, side + widened(index))
    }

    static func inset(_ width: CGFloat) -> CGFloat { (width - side - widening) / 2 }

    static func contentWidth(count: Int, width: CGFloat) -> CGFloat {
        count == 0 ? width : 2 * inset(width) + CGFloat(count) * pitch - gap + widening
    }

    override var flipsHorizontallyInOppositeLayoutDirection: Bool { true }

    private var count: Int { collectionView?.numberOfItems(inSection: 0) ?? 0 }
    private var bounds: CGRect { collectionView?.bounds ?? .zero }
    private var leftToRight: Bool { collectionView?.effectiveUserInterfaceLayoutDirection != .rightToLeft }

    // Where the row's centre is, in tiles from the first, at a content offset.
    func position(at offset: CGFloat) -> CGFloat {
        let leading = leftToRight ? offset : Self.contentWidth(count: count, width: bounds.width) - bounds.width - offset
        return leading / Self.pitch
    }

    // The content offset that puts the row's centre `position` tiles from the first.
    func offset(at position: CGFloat) -> CGFloat {
        let leading = position * Self.pitch
        return leftToRight ? leading : Self.contentWidth(count: count, width: bounds.width) - bounds.width - leading
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: Self.contentWidth(count: count, width: bounds.width), height: bounds.height)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool { true }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let count = count
        guard count > 0 else { return [] }
        let inset = Self.inset(bounds.width)
        let tiles = { (rect: CGRect) in
            (max(0, Int(((rect.minX - inset - Self.widening) / Self.pitch).rounded(.down))),
             min(count - 1, Int(((rect.maxX - inset) / Self.pitch).rounded(.up))))
        }
        // A mirrored row may ask in either side's terms: both are answered, and the collection view keeps what it needs.
        let mirrored = CGRect(x: Self.contentWidth(count: count, width: bounds.width) - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
        let (first, last) = leftToRight ? tiles(rect) : (min(tiles(rect).0, tiles(mirrored).0), max(tiles(rect).1, tiles(mirrored).1))
        guard first <= last else { return [] }
        return (first...last).compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.item < count else { return nil }
        let span = Self.span(of: indexPath.item, at: position(at: bounds.minX), count: count, width: bounds.width)
        let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attributes.frame = CGRect(x: span.x, y: (bounds.height - Self.side) / 2, width: span.width, height: Self.side)
        return attributes
    }
}

// A tile: the item's in-memory thumbnail once its file is downloaded, a plain fill before, and a video glyph on a video.
@MainActor
final class MediaGalleryStripCell: UICollectionViewCell {
    static let reuse = "MediaGalleryStripCell"
    private let image = UIImageView()
    private let glyph = UIImageView(image: UIImage(systemName: "video.fill"))
    private var itemID: String?
    private var shownFile: URL?
    private var observation: GalleryObservation?
    private var loading: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .tertiarySystemFill
        contentView.layer.cornerRadius = 3
        contentView.layer.cornerCurve = .continuous
        contentView.clipsToBounds = true
        image.contentMode = .scaleAspectFill
        image.clipsToBounds = true
        image.accessibilityIgnoresInvertColors = true
        image.frame = contentView.bounds
        image.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(image)
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
        glyph.tintColor = .white
        glyph.layer.shadowColor = UIColor.black.cgColor
        glyph.layer.shadowOpacity = 0.5
        glyph.layer.shadowRadius = 1.5
        glyph.layer.shadowOffset = .zero
        glyph.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(glyph)
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 4),
            glyph.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func prepareForReuse() {
        super.prepareForReuse()
        observation?.cancel()
        observation = nil
        loading?.cancel()
        loading = nil
        itemID = nil
        shownFile = nil
        image.image = nil
    }

    func show(_ item: ChatLibraryItem, model: AppModel) {
        glyph.isHidden = item.attachment?.isVideo != true
        guard itemID != item.id else { return }
        itemID = item.id
        observation?.cancel()
        observation = GalleryObservation(read: { _ = model.localFile(for: item) }, changed: { [weak self] in self?.load(item, model: model) })
        load(item, model: model)
    }

    // The file arrives through the model, as it does for the page; the thumbnail is decoded only into memory.
    private func load(_ item: ChatLibraryItem, model: AppModel) {
        let account = item.message.accountID
        guard itemID == item.id, model.accountID == account else { return }
        let file = model.localFile(for: item)
        guard file != shownFile else { return }
        shownFile = file
        loading?.cancel()
        guard let file, let mediaType = item.attachment?.mediaType else {
            image.image = nil
            return
        }
        image.image = AttachmentThumbnails.cached(for: file)
        guard image.image == nil else { return }
        loading = Task { [weak self] in
            let thumbnail = await AttachmentThumbnails.image(for: file, mediaType: mediaType)
            guard let self, !Task.isCancelled, itemID == item.id, shownFile == file, model.accountID == account else { return }
            image.image = thumbnail
        }
    }
}

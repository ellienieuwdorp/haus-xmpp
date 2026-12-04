import UIKit

// What an album changes of the bubble that shows one of its photos or videos.
@MainActor
struct AlbumTileParts {
    let bubble: UIView
    let width: NSLayoutConstraint
    let height: NSLayoutConstraint
    let leading: NSLayoutConstraint
    let trailing: NSLayoutConstraint
    let bottom: NSLayoutConstraint

    init(_ bubble: UIView, width: NSLayoutConstraint, height: NSLayoutConstraint, leading: NSLayoutConstraint, trailing: NSLayoutConstraint,
         bottom: NSLayoutConstraint) {
        (self.bubble, self.width, self.height) = (bubble, width, height)
        (self.leading, self.trailing, self.bottom) = (leading, trailing, bottom)
    }
}

@MainActor
protocol AlbumTileCell: UICollectionViewCell {
    var tileParts: AlbumTileParts { get }
    var media: BubbleMediaView { get }
    func fitReactions(cellWidth: CGFloat)
}

// An album is one row: its first photo or video is the row's own cell, which holds a cell like itself for each of the
// others. Every tile therefore has the menu, reactions, reply swipe and VoiceOver element of a message.
@MainActor
final class AlbumTiles<Cell: AlbumTileCell> {
    private struct Placement {
        let top: NSLayoutConstraint
        let leading: NSLayoutConstraint
        let trailing: NSLayoutConstraint
        let height: NSLayoutConstraint
    }

    private static var sideMargin: CGFloat { 16 }
    private(set) var further: [Cell] = []
    private var placements: [Placement] = []
    private lazy var highlight = TimelineHighlightView()

    func cells(for row: TimelineRow, in host: Cell) -> [(cell: Cell, row: TimelineRow, id: String)] {
        while further.count > row.furtherTiles.count {
            further.removeLast().removeFromSuperview()
            placements.removeLast()
        }
        while further.count < row.furtherTiles.count { add(to: host) }
        setOnScreen(host.media.isOnScreen, in: host)
        return zip([host] + further, row.tiles).map { ($0, $1, $1.message.id) }
    }

    // An animation plays only on screen.
    func setOnScreen(_ onScreen: Bool, in host: Cell) { for cell in [host] + further { cell.media.isOnScreen = onScreen } }

    private func add(to host: Cell) {
        let cell = Cell(frame: .zero)
        cell.translatesAutoresizingMaskIntoConstraints = false
        // The grid gives the tile its height.
        cell.tileParts.bottom.isActive = false
        host.contentView.addSubview(cell)
        let bubble = host.tileParts.bubble
        let placement = Placement(top: cell.topAnchor.constraint(equalTo: bubble.topAnchor),
                                  leading: cell.leadingAnchor.constraint(equalTo: bubble.leadingAnchor),
                                  trailing: cell.trailingAnchor.constraint(equalTo: bubble.leadingAnchor),
                                  height: cell.heightAnchor.constraint(equalToConstant: 0))
        // A tile is resized in steps, and its photo before its cell.
        (placement.trailing.priority, placement.height.priority) = (.init(999), .init(999))
        NSLayoutConstraint.activate([placement.top, placement.leading, placement.trailing, placement.height])
        further.append(cell)
        placements.append(placement)
    }

    // The bubble's width: the tile's in an album, and the album's for the caption that closes it.
    func fit(_ row: TimelineRow?, width: CGFloat, widest: CGFloat, rowWidth: CGFloat, in host: Cell) -> CGFloat {
        let parts = host.tileParts
        parts.leading.constant = Self.sideMargin
        parts.trailing.constant = -Self.sideMargin
        guard let row, let album = row.album else { return row?.isCaption == true ? widest : width }
        let grid = album.grid(oneColumn: host.traitCollection.preferredContentSizeCategory.isAccessibilityCategory)
        let below = row.tiles.map { $0.message.reactions.isEmpty ? 0 : ReactionPill.roomBelowBubble }
        let frames = grid.frames(width: widest) { below[$0] }
        let height = zip(frames, below).map { $0.maxY + $1 }.max() ?? 0
        let own = frames[0], outgoing = row.message.isOutgoing
        if outgoing { parts.trailing.constant -= widest - own.width }
        parts.height.constant = own.height
        parts.bottom.constant = own.height - height
        // A line's outer tile reaches the row's edge, so a reply swipe may start beside it, as beside any bubble.
        let free = rowWidth - Self.sideMargin - widest
        for (index, cell) in further.enumerated() {
            let frame = frames[index + 1], placement = placements[index], tile = cell.tileParts
            placement.top.constant = frame.minY
            placement.leading.constant = frame.minX - (outgoing && frame.minX == 0 ? free : 0)
            placement.trailing.constant = frame.maxX + (!outgoing && frame.maxX == widest ? free : 0)
            placement.height.constant = frame.height + below[index + 1]
            (tile.leading.constant, tile.trailing.constant) = (0, 0)
            (tile.width.constant, tile.height.constant) = (frame.width, frame.height)
            cell.fitReactions(cellWidth: frame.width + 2 * Self.sideMargin)
        }
        return own.width
    }

    // Of the host's row, the part that acts on its own tile.
    func hostOwns(_ point: CGPoint, in host: Cell) -> Bool {
        guard host.bounds.contains(point), !further.isEmpty else { return host.bounds.contains(point) }
        let own = host.tileParts.bubble.convert(host.tileParts.bubble.bounds, to: host)
        return own.minY...own.maxY ~= point.y && !further.contains { $0.convert($0.bounds, to: host).contains(point) }
    }

    // Behind a message, or over a tile, whose photo hides what is behind it.
    func highlight(_ shown: Bool, animated: Bool, tile: Bool, band: TimelineHighlightView, in host: Cell) {
        if tile, highlight.superview == nil {
            highlight.strength = 0.4
            highlight.frame = host.tileParts.bubble.bounds
            highlight.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.tileParts.bubble.addSubview(highlight)
        }
        band.show(shown && !tile, animated: animated)
        highlight.show(shown && tile, animated: animated)
    }
}

// Finds an album's row by any message in it.
final class TimelineDataSource: UICollectionViewDiffableDataSource<Int, String> {
    var rowID: (String) -> String = { $0 }

    override func indexPath(for itemIdentifier: String) -> IndexPath? { super.indexPath(for: rowID(itemIdentifier)) }
}

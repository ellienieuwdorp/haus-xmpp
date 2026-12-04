import AppKit
import SwiftUI

// An album's photo or video: its place in the grid, from the album's top leading corner.
struct MacAlbumTile: Equatable, Sendable {
    let frame: CGRect
    let albumWidth: CGFloat
    let corners: BubbleMediaCorners
    // Beside the album rather than beside another tile, where the hover toolbar has room.
    let isOuter: Bool
}

extension MacRowMeasurer {
    // An album's record is its first tile's, with a record for each of the others; only their reactions need measuring.
    func arrangingAlbum(_ record: MacRowLayout) -> MacRowLayout {
        guard let album = record.input.row.album else { return record }
        let inputs = [record.input] + record.input.furtherTiles
        let width = record.bubbleFrame.width, outgoing = record.input.isOutgoing
        let below = inputs.map { $0.reactions.isEmpty ? 0 : metrics.pillHeight + Self.roundPills }
        let frames = album.grid().frames(width: width) { below[$0] }
        let radius = MacTimelineMetrics.cornerRadius
        let records = inputs.indices.map { index -> MacRowLayout in
            let frame = frames[index], first = index == 0
            let tile = MacAlbumTile(frame: frame, albumWidth: width, corners: inputs[index].row.corners(radius: radius, tail: radius),
                                    isOuter: outgoing ? frame.minX == 0 : frame.maxX == width)
            // The cell mirrors a sent message, which puts the first tile back on the leading side of its album.
            let inset = outgoing ? width - frame.maxX : 0
            let origin = first ? CGPoint(x: record.bubbleFrame.minX + inset, y: record.bubbleFrame.minY) : .zero
            return self.tile(tile, of: inputs[index], at: origin, below: below[index], in: first ? record : nil)
        }
        var row = records[0]
        row.furtherTiles = Array(records.dropFirst())
        row.height = ceil(record.bubbleFrame.minY + (zip(frames, below).map { $0.maxY + $1 }.max() ?? 0))
        return row
    }

    // The pills reach 3 pt into the bubble and keep 6 pt below them, as under any bubble.
    private static var roundPills: CGFloat { 3 }

    private func tile(_ tile: MacAlbumTile, of input: MacRowInput, at origin: CGPoint, below: CGFloat, in album: MacRowLayout?) -> MacRowLayout {
        let bubble = CGRect(origin: origin, size: tile.frame.size)
        let shown = shownPills(naturalWidths(input).pills, room: max(1, bubble.width - 20))
        let pills = input.reactions.isEmpty ? [] : pills(input, shown: shown)
        let footer = MacFooterView.frames(input, bubble: bubble, extras: bubble, footerTop: 0, footerHeight: metrics.footerHeight).footer
        let reactions = CGRect(x: bubble.minX + 10, y: bubble.maxY - 3, width: rowWidth(pills), height: metrics.pillHeight)
        let key = album?.key ?? MacRowLayout.Key(id: input.id, revision: input.revision, contentWidth: bubble.width - 2 * MacTimelineMetrics.bubblePaddingH)
        return MacRowLayout(key: key, input: input, height: bubble.maxY + below, headings: album?.headings ?? MacRowHeadings(bottom: 0),
                            authorFrame: album?.authorFrame, bubbleFrame: bubble, extrasFrame: bubble, textFrame: nil, footerFrame: footer,
                            reactionsFrame: pills.isEmpty ? nil : reactions, pills: pills, drawsWhole: true, provisional: false, tile: tile)
    }
}

extension MacRowInput {
    // A caption is as wide as the album it closes.
    var fixedWidth: CGFloat? { row.isCaption ? MacTimelineMetrics.previewContentWidth : extras?.fixedWidth }
}

extension MacRowLayout {
    // From the bubble's side padding to its other.
    var contentWidth: CGFloat { tile.map { $0.frame.width - 2 * MacTimelineMetrics.bubblePaddingH } ?? key.contentWidth }
    var tiles: [MacRowLayout] { [self] + furtherTiles }

    // Where a message of this row lies, down from the row's top.
    func span(of id: String) -> ClosedRange<CGFloat>? {
        guard let tile = furtherTiles.first(where: { $0.key.id == id }) else { return nil }
        let top = bubbleFrame.minY + (tile.tile?.frame.minY ?? 0)
        return top...(top + tile.height)
    }
}

// The cells for an album's further tiles, which lie over its first one's, and what marks a tile whose photo covers the
// bubble. The free room beside a line belongs to the tile next to it, as beside any bubble.
@MainActor final class MacAlbumTiles {
    private(set) var further: [MacTimelineMessageCell] = []
    private(set) var isFocused = false
    private var mark: MacTileMarkView?

    func show(_ layout: MacRowLayout, in host: MacTimelineMessageCell) {
        while further.count > layout.furtherTiles.count { further.removeLast().removeFromSuperview() }
        while further.count < layout.furtherTiles.count {
            let cell = MacTimelineMessageCell(drawsWhole: true, context: host.context)
            cell.autoresizingMask = []
            host.addSubview(cell)
            further.append(cell)
        }
        host.bubble.layer?.maskedCorners = layout.input.row.isCaption ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
    }

    var accessibilityElements: [Any] { NSAccessibility.unignoredChildren(from: further) }

    func place(in host: MacTimelineMessageCell) {
        mark?.frame = host.bubbleFrame
        guard let layout = host.layoutRecord, let own = layout.tile else { return }
        let outgoing = layout.input.isOutgoing, side = MacTimelineMetrics.sidePadding
        let leading = outgoing ? host.bounds.width - side - own.albumWidth : side
        for (cell, record) in zip(further, layout.furtherTiles) {
            guard let tile = record.tile else { continue }
            let minX = outgoing && tile.isOuter ? 0 : leading + tile.frame.minX
            let maxX = !outgoing && tile.isOuter ? host.bounds.width : leading + tile.frame.maxX
            cell.frame = CGRect(x: minX, y: layout.bubbleFrame.minY + tile.frame.minY, width: maxX - minX, height: record.height)
        }
    }

    // False for an ordinary bubble, which marks itself.
    func marks(_ host: MacTimelineMessageCell, focused: Bool) -> Bool {
        isFocused = focused
        guard let tile = host.layoutRecord?.tile else { mark?.isHidden = true; return false }
        if mark == nil, focused || host.highlighted {
            let view = MacTileMarkView()
            host.addSubview(view)
            view.frame = host.bubbleFrame
            mark = view
        }
        mark?.show(focused: focused, highlighted: host.highlighted, accent: host.context.accent, corners: tile.corners)
        return true
    }
}

// A row keeps its bottom when what is in sight changes. An album grows at its end and may split into rows, so there its
// first tile keeps its top.
struct MacAnchorEdges {
    let top: CGFloat
    let bottom: CGFloat
    let isAlbum: Bool

    func origin(holding held: MacAnchorEdges) -> CGFloat { isAlbum || held.isAlbum ? top - held.top : bottom - held.bottom }
}

final class MacTileMarkView: NSView {
    private let shape = CAShapeLayer()
    private var corners = BubbleMediaCorners()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        autoresizingMask = []
        shape.lineWidth = 4
        layer?.addSublayer(shape)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(focused: Bool, highlighted: Bool, accent: AccentTheme, corners: BubbleMediaCorners) {
        isHidden = !focused && !highlighted
        self.corners = corners
        effectiveAppearance.performAsCurrentDrawingAppearance {
            shape.fillColor = highlighted ? accent.tint.withAlphaComponent(0.4).cgColor : nil
            shape.strokeColor = focused ? NSColor.keyboardFocusIndicatorColor.cgColor : nil
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // The ring's stroke stays inside the tile; the highlight alone covers all of it.
        let inset: CGFloat = shape.strokeColor == nil ? 0 : shape.lineWidth / 2
        let radii = RectangleCornerRadii(topLeading: corners.topLeading, bottomLeading: corners.bottomLeading,
                                         bottomTrailing: corners.bottomTrailing, topTrailing: corners.topTrailing)
        shape.path = UnevenRoundedRectangle(cornerRadii: radii, style: .continuous).path(in: bounds.insetBy(dx: inset, dy: inset)).cgPath
    }
}

extension MacTimelineMessageCell {
    var tiles: [MacTimelineMessageCell] { [self] + album.further }

    func tile(showing id: String) -> MacTimelineMessageCell { album.further.first { $0.message?.id == id } ?? self }

    // The one under a point; nil beside an album's other lines, where its first tile's cell shows through.
    func tile(at point: NSPoint, in view: NSView) -> MacTimelineMessageCell? {
        let point = convert(point, from: view)
        if let tile = album.further.first(where: { $0.frame.contains(point) }) { return tile }
        return album.further.isEmpty || point.y <= bubbleFrame.maxY ? self : nil
    }
}

extension MacTimelineController {
    var messages: [TimelineMessage] { rows.flatMap(\.tiles).map(\.message) }

    static func indexByID(of rows: [TimelineRow]) -> [String: Int] {
        Dictionary(rows.enumerated().flatMap { index, row in row.tiles.map { ($0.message.id, index) } }, uniquingKeysWith: { first, _ in first })
    }
}

extension MacTimelineTableController {
    func row(of id: String) -> Int? { indexByID[id] ?? entries.firstIndex { entry in entry.messages.contains { $0.id == id } } }

    // A tile of an album stands for itself: the keyboard goes through them in turn.
    func placedRows() -> [TimelineScrollPolicy.PlacedRow] {
        placedEntries().flatMap { placed -> [TimelineScrollPolicy.PlacedRow] in
            (row(of: placed.id).map { entries[$0].messages } ?? []).map { message in
                let span = edges(of: message.id, from: placed.top) ?? (placed.top, placed.bottom)
                return TimelineScrollPolicy.PlacedRow(id: message.id, index: placed.index, top: span.0, bottom: span.1, dayHeader: placed.dayHeader)
            }
        }
    }

    // Where the row's top goes for its message to lie at `top`.
    func rowTop(at top: CGFloat, row: Int, message edges: (top: CGFloat, bottom: CGFloat)) -> CGFloat {
        let reachable = TimelineScrollPolicy.reachableTop(top, rowHeight: edges.bottom - edges.top, frameHeight: frameHeight)
        return reachable + frameEdges(ofRow: row).top - edges.top
    }

    func newestRead(in row: Int) -> String? {
        entries[row].messages.last { TimelineScrollPolicy.reads(frameEdges(of: $0.id, row: row), visibleHeight: frameHeight) }?.id
    }

    func anchorEdges(of id: String, row: Int, from origin: CGFloat = 0) -> MacAnchorEdges {
        let rect = table.rect(ofRow: row), layout = layouts[entries[row].id]
        let top = layout.map { $0.span(of: id)?.lowerBound ?? $0.bubbleFrame.minY } ?? 0
        return MacAnchorEdges(top: rect.maxY - top - origin, bottom: rect.minY - origin, isAlbum: layout?.furtherTiles.isEmpty == false)
    }

    func frameEdges(of id: String, row: Int) -> (top: CGFloat, bottom: CGFloat) {
        let edges = frameEdges(ofRow: row)
        return self.edges(of: id, from: edges.top) ?? edges
    }

    private func edges(of id: String, from top: CGFloat) -> (top: CGFloat, bottom: CGFloat)? {
        guard let row = row(of: id), let span = layouts[entries[row].id]?.span(of: id) else { return nil }
        return (top + span.lowerBound, top + span.upperBound)
    }
}

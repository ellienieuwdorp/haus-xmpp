import CoreGraphics
import Foundation

// Photos and videos sent together show as one album. Only the timeline groups them: each stays its own message, and a
// tile acts on its own.
struct TimelineAlbum: Equatable {
    static let pause: TimeInterval = 60
    static let mostTiles = ComposerPlan.trayLimit

    // The album's first message, whose row holds the others.
    let id: String
    let index: Int
    let count: Int
    let hasCaption: Bool
    // The last tile has more than a time to say, and a line to itself to say it on.
    let endsWide: Bool

    func grid(oneColumn: Bool = false) -> AlbumGrid { AlbumGrid(count: count, oneColumn: oneColumn, endsWide: endsWide) }

    // After the rows are built, so a day header, the unread divider and another sender always start a bubble of their own.
    static func grouping(_ rows: [TimelineRow]) -> [TimelineRow] {
        var grouped: [TimelineRow] = []
        var tiles: [TimelineRow] = []
        func close(hasCaption: Bool) {
            if let row = row(of: tiles, hasCaption: hasCaption) { grouped.append(row) }
            tiles = []
        }
        for var row in rows {
            let follows = tiles.last.map { row.follows($0.message) } ?? false
            if row.message.fitsAlbum {
                if !follows || tiles.count == mostTiles { close(hasCaption: false) }
                tiles.append(row)
            } else {
                row.isCaption = follows && tiles.count > 1 && row.message.attachment == nil && row.message.reply == nil && !row.message.showsPlaceholder
                close(hasCaption: row.isCaption)
                grouped.append(row)
            }
        }
        close(hasCaption: false)
        return grouped
    }

    private static func row(of tiles: [TimelineRow], hasCaption: Bool) -> TimelineRow? {
        guard let first = tiles.first, let last = tiles.last, tiles.count > 1 else { return tiles.first }
        let endsWide = !hasCaption && (last.message.securityNotice != nil || last.message.returned != nil)
        let members = tiles.enumerated().map { index, tile in
            TimelineRow(message: tile.message, dateHeader: tile.dateHeader, startsRun: tile.startsRun, endsRun: last.endsRun,
                        showsUnreadDivider: tile.showsUnreadDivider, startsOlderEncryption: tile.startsOlderEncryption,
                        album: TimelineAlbum(id: first.message.id, index: index, count: tiles.count, hasCaption: hasCaption, endsWide: endsWide))
        }
        var row = members.first
        row?.furtherTiles = Array(members.dropFirst())
        return row
    }
}

extension TimelineMessage {
    fileprivate var fitsAlbum: Bool {
        attachment?.showsPreview == true && body.isEmpty && !showsPlaceholder && reply == nil && linkPreview == nil
    }
    var awaitsFile: Bool { attachment.map { $0.localURL == nil } == true && !showsPlaceholder }
}

extension TimelineRow {
    fileprivate func follows(_ previous: TimelineMessage) -> Bool {
        guard !startsRun, let sent = message.sentAt, let before = previous.sentAt else { return false }
        return abs(sent.timeIntervalSince(before)) <= TimelineAlbum.pause && message.securityNotice == previous.securityNotice
    }

    // The row in the list: for a tile, its album's.
    var rowID: String { album?.id ?? message.id }
    var tiles: [TimelineRow] { [self] + furtherTiles }
    var newest: TimelineMessage { furtherTiles.last?.message ?? message }

    // One time and receipt speak for an album: the caption's, or the last tile's. Other tiles say only what needs saying.
    private var hasQuietFooter: Bool { album.map { $0.hasCaption || $0.index < $0.count - 1 } ?? false }
    var footerText: String? {
        hasQuietFooter || !message.showsFooterText ? nil : message.footerText
    }
    var statusGlyph: MessageStatusGlyph? {
        guard hasQuietFooter else { return message.statusGlyph }
        switch message.statusGlyph {
        case .sending, .failed: return message.statusGlyph
        default: return nil
        }
    }
    var showsFooter: Bool { footerText != nil || statusGlyph != nil || message.isStarred || !hasQuietFooter }

    // A caption and its album meet as two tiles do, and so does a tile with its neighbours.
    func corners(radius: CGFloat, tail: CGFloat, oneColumn: Bool = false) -> BubbleMediaCorners {
        let joined = BubbleInsetCorners.besideStraightEdge
        let bottom = album?.hasCaption == true ? joined : radius
        let end = album?.hasCaption != true && endsRun ? tail : bottom
        let bubble = BubbleMediaCorners(topLeading: isCaption ? joined : radius, topTrailing: isCaption ? joined : radius,
                                        bottomLeading: message.isOutgoing ? bottom : end, bottomTrailing: message.isOutgoing ? end : bottom)
        guard let album else { return bubble }
        return album.grid(oneColumn: oneColumn).corners(of: album.index, in: bubble)
    }
}

// Two tiles a line, or three on a line above the last, so the time always has a wide tile to lie on. Accessibility text
// sizes get one tile a line.
struct AlbumGrid: Equatable {
    static let gap: CGFloat = 2

    let lines: [Range<Int>]

    init(count: Int, oneColumn: Bool = false, endsWide: Bool = false) {
        let shared = endsWide ? count - 1 : count
        var lines: [Range<Int>] = []
        var next = 0
        while next < shared {
            let above = shared - next - 2
            let taken = oneColumn || above == 1 ? 1 : above == 0 || above == 2 || above == 4 ? 2 : 3
            lines.append(next..<min(shared, next + taken))
            next += taken
        }
        if endsWide { lines.append(shared..<count) }
        self.lines = lines
    }

    // `below` is the room a tile's reactions take under it. Widths come out whole, and a line's last tile takes the rest.
    func frames(width: CGFloat, below: (Int) -> CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var y: CGFloat = 0
        for line in lines {
            let side = floor((width - CGFloat(line.count - 1) * Self.gap) / CGFloat(line.count))
            let height = line.count == 1 ? round(width * 2 / 3) : side
            for column in 0..<line.count {
                let x = CGFloat(column) * (side + Self.gap)
                frames.append(CGRect(x: x, y: y, width: column == line.count - 1 ? width - x : side, height: height))
            }
            y += height + Self.gap + (line.map(below).max() ?? 0)
        }
        return frames
    }

    // A tile has the bubble's corner where it fills that corner.
    func corners(of index: Int, in bubble: BubbleMediaCorners) -> BubbleMediaCorners {
        let inner = BubbleInsetCorners.besideStraightEdge
        let first = lines.first ?? 0..<0, last = lines.last ?? 0..<0
        return BubbleMediaCorners(topLeading: index == first.lowerBound ? bubble.topLeading : inner,
                                  topTrailing: index == first.upperBound - 1 ? bubble.topTrailing : inner,
                                  bottomLeading: index == last.lowerBound ? bubble.bottomLeading : inner,
                                  bottomTrailing: index == last.upperBound - 1 ? bubble.bottomTrailing : inner)
    }
}

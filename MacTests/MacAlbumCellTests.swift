import AppKit
import XCTest
@testable import HausXMPP

// The Mac counterpart of the iPhone's `AlbumCellTests`, laid out in no window.
@MainActor
final class MacAlbumCellTests: XCTestCase {
    private func photo(_ index: Int, outgoing: Bool) -> TimelineMessage {
        TimelineMessage(id: "p\(index)", body: "", isOutgoing: outgoing, isStarred: false,
                        attachment: TimelineAttachment(name: "p.jpg", mediaType: "image/jpeg", size: 1_000, width: 1200, height: 900),
                        sentAt: Date(timeIntervalSince1970: 1_789_380_000 + Double(index)), status: outgoing ? .displayed : nil,
                        reactions: index == 1 ? [TimelineReaction(emoji: "❤️", count: 1, isSelected: false)] : [], canReact: true)
    }

    func testEachTileSpeaksForItsOwnMessageInsideTheRow() throws {
        let context = MacTimelineCellContext(), width: CGFloat = 700, side = MacTimelineMetrics.sidePadding
        for outgoing in [true, false] {
            let row = try XCTUnwrap(TimelineItems.rows(for: (0..<3).map { photo($0, outgoing: outgoing) }, albums: true).first)
            let input = MacBubbleTextBuilder.input(row, revision: 0, isGroup: false, accent: context.accent, body: MacTimelineMetrics.shared.body)
            let layout = MacRowMeasurer(metrics: .shared, sizer: MacExtrasSizer(), natural: MacNaturalWidths()).layout(input, tableWidth: width)
            let cell = MacTimelineMessageCell(drawsWhole: true, context: context)
            cell.frame = CGRect(x: 0, y: 0, width: width, height: layout.height)
            cell.configure(layout, message: row.message)
            for (tile, record) in zip(cell.album.further, layout.furtherTiles) { tile.configure(record, message: record.input.message) }
            cell.layoutSubtreeIfNeeded()

            let elements = NSAccessibility.unignoredChildren(from: [cell]).compactMap { $0 as? MacTimelineMessageElement }
            XCTAssertEqual(elements.compactMap(\.message?.id), ["p0", "p1", "p2"])
            let radius = MacTimelineMetrics.cornerRadius
            XCTAssertEqual(layout.tiles.compactMap(\.tile?.corners.topLeading), [radius, 4, 4], "only the album's own corners are round")
            XCTAssertEqual(layout.tiles.compactMap(\.tile?.corners.bottomTrailing), [4, 4, radius], "only the album's own corners are round")
            let bubbles = cell.tiles.map { $0.convert($0.bubbleFrame, to: cell) }
            XCTAssertEqual(bubbles.map(\.minX).min() ?? 0, outgoing ? width - side - (layout.tile?.albumWidth ?? 0) : side, accuracy: 0.5)
            for (index, bubble) in bubbles.enumerated() {
                XCTAssertTrue(cell.bounds.contains(bubble), "p\(index)")
                XCTAssertTrue(cell.tile(at: CGPoint(x: bubble.midX, y: bubble.midY), in: cell) === cell.tiles[index], "p\(index) answers a click on it")
                XCTAssertFalse(bubbles[..<index].contains { $0.intersects(bubble) }, "p\(index) overlaps another")
            }
        }
    }

    // Ten photos are taller than the window: each is brought whole into sight, not just their row.
    func testEachTileOfATallAlbumCanBeBroughtIntoSight() throws {
        let table = MacTimelineTableController()
        let rows = TimelineItems.rows(for: (0..<10).map { photo($0, outgoing: false) }, albums: true)
        table.reload(MacTimelineContent(isLoaded: true, rows: rows), at: .newest)
        table.view.frame = CGRect(x: 0, y: 0, width: 700, height: 300)
        table.view.layoutSubtreeIfNeeded()
        for id in ["p1", "p9", "p4"] {
            table.center(id)
            let tile = table.frameEdges(of: id, row: try XCTUnwrap(table.row(of: id), id))
            XCTAssertGreaterThanOrEqual(tile.top, -0.5, id)
            XCTAssertLessThanOrEqual(tile.bottom, table.frameHeight + 0.5, id)
        }
    }
}

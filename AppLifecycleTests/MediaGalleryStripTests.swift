import UIKit
import XCTest
@testable import HausXMPP

@MainActor
final class MediaGalleryStripTests: XCTestCase {
    private typealias Layout = MediaGalleryStripLayout
    private let width: CGFloat = 393
    private let count = 12

    private func spans(at position: CGFloat) -> [(x: CGFloat, width: CGFloat)] {
        (0..<count).map { Layout.span(of: $0, at: position, count: count, width: width) }
    }

    // The offset `index * pitch` puts that tile, the widest, at the row's centre; the last one's offset is the row's end.
    func testEachTileCentresAtItsOwnOffsetAndIsTheWidestThere() {
        for index in [0, 5, count - 1] {
            let offset = CGFloat(index) * Layout.pitch
            let row = spans(at: CGFloat(index))
            XCTAssertEqual(row[index].x + row[index].width / 2, offset + width / 2, accuracy: 0.001, "tile \(index)")
            XCTAssertEqual(row[index].width, Layout.side + Layout.widening, accuracy: 0.001)
            XCTAssertEqual(row.map(\.width).max(), row[index].width)
            XCTAssertEqual(row.filter { abs($0.width - Layout.side) < 0.001 }.count, count - 1, "the others are plain tiles")
        }
        XCTAssertEqual(Layout.contentWidth(count: count, width: width) - width, CGFloat(count - 1) * Layout.pitch, accuracy: 0.001,
                       "the last tile centres at the furthest offset")
    }

    // Between two tiles the widening passes from one to the other: the gaps stay even and the row never jumps.
    func testTheWideningMovesSmoothlyWithoutOverlap() {
        for position: CGFloat in [3, 3.25, 3.5, 3.9, 4] {
            let row = spans(at: position)
            for (left, right) in zip(row, row.dropFirst()) {
                XCTAssertEqual(right.x - (left.x + left.width), Layout.gap, accuracy: 0.001, "at \(position)")
            }
            XCTAssertEqual(row.map(\.width).reduce(0, +), CGFloat(count) * Layout.side + Layout.widening, accuracy: 0.001)
        }
        let halfway = spans(at: 3.5)
        XCTAssertEqual(halfway[3].width, halfway[4].width, accuracy: 0.001)
        XCTAssertEqual(halfway[4].x - Layout.gap / 2, 3.5 * Layout.pitch + width / 2, accuracy: 0.001, "the row's centre is between them")
        XCTAssertEqual(spans(at: -2)[0].width, Layout.side + Layout.widening, accuracy: 0.001, "pulled past the end, the first stays wide")
    }
}

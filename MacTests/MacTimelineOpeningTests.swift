import AppKit
import XCTest
@testable import HausXMPP

// The real table in no window, whose rows run upwards from the newest message.
@MainActor
final class MacTimelineOpeningTests: XCTestCase {
    private func opened(unread: Int) -> MacTimelineTableController {
        let messages = (0..<60).map { TimelineMessage(id: "\($0)", body: "Message \($0)", isOutgoing: false, isStarred: false) }
        let table = MacTimelineTableController()
        table.reload(MacTimelineContent(isLoaded: true, rows: TimelineItems.rows(for: messages, firstUnreadID: "\(60 - unread)")), at: .opening)
        table.view.frame = CGRect(x: 0, y: 0, width: 700, height: 600)
        table.view.layoutSubtreeIfNeeded()
        return table
    }

    // The bars arrive after the table's first layout and must not leave the divider under them.
    func testAChatWithMoreThanAScreenOfUnreadOpensAtTheDivider() throws {
        let table = opened(unread: 40)
        XCTAssertEqual(try XCTUnwrap(table.unreadTop), 0, accuracy: 0.5)
        table.setBars(banner: 50, bottom: 60)
        XCTAssertEqual(try XCTUnwrap(table.unreadTop), 0, accuracy: 0.5)
        XCTAssertGreaterThan(table.distanceFromBottom, table.frameHeight)
    }

    func testAChatWithAFewUnreadOpensAtTheNewest() throws {
        let table = opened(unread: 3)
        XCTAssertEqual(table.distanceFromBottom, 0, accuracy: 0.5)
        XCTAssertGreaterThan(try XCTUnwrap(table.unreadTop), 0)
    }
}

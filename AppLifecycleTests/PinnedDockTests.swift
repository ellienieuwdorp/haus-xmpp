import SwiftUI
import XCTest
@testable import HausXMPP

final class PinnedDockTests: XCTestCase {
    func testUpToFourTilesStandCentredAndMoreScroll() {
        XCTAssertEqual(PinnedDockLayout.arrangement(tileCount: 1), .centred)
        XCTAssertEqual(PinnedDockLayout.arrangement(tileCount: 4), .centred)
        XCTAssertEqual(PinnedDockLayout.arrangement(tileCount: 5), .carousel)
        XCTAssertEqual(PinnedDockLayout.arrangement(tileCount: 9), .carousel)
    }

    // Seven pins on a 390 pt row: four stand whole at rest, the fifth is cut.
    func testEdgeMarkersSumUnreadMessagesInPinsBeyondEachEdge() {
        let unread = [0, 2, 0, 0, 0, 3, 1]
        let atRest = PinnedDockLayout.fullyVisible(count: unread.count, offset: 0, width: 390)
        XCTAssertEqual(atRest, 0..<4)
        let rest = PinnedDockLayout.edgeMarkers(unread: unread, visible: atRest)
        XCTAssertNil(rest.leading)
        XCTAssertEqual(rest.trailing, PinnedDockLayout.EdgeMarker(unread: 4, target: 5))

        let scrolled = PinnedDockLayout.fullyVisible(count: unread.count, offset: 3 * PinnedDockLayout.pitch, width: 390)
        XCTAssertEqual(scrolled, 3..<7)
        let end = PinnedDockLayout.edgeMarkers(unread: unread, visible: scrolled)
        XCTAssertEqual(end.leading, PinnedDockLayout.EdgeMarker(unread: 2, target: 1))
        XCTAssertNil(end.trailing)

        XCTAssertNil(PinnedDockLayout.edgeMarkers(unread: [0, 0, 0, 0, 0], visible: 0..<4).trailing)
    }

    func testCapsuleShowsTheFirstThreeFacesAndOneLoudUnreadTotal() {
        XCTAssertEqual(PinnedDockLayout.capsuleFaces(["a", "b", "c", "d"]), ["a", "b", "c"])
        XCTAssertEqual(PinnedDockLayout.capsuleFaces(["a"]), ["a"])
        let unread = [PinnedDockLayout.loudUnread(2, isMuted: false, isBlocked: false), PinnedDockLayout.loudUnread(4, isMuted: true, isBlocked: false),
                      PinnedDockLayout.loudUnread(7, isMuted: false, isBlocked: true), PinnedDockLayout.loudUnread(3, isMuted: false, isBlocked: false)]
        XCTAssertEqual(PinnedDockLayout.unreadTotal(unread), 5)
    }

    func testADraggedPinLandsByWholeColumnsWhileTheOthersMakeRoom() {
        let pitch = PinnedDockLayout.pitch
        XCTAssertEqual(PinnedDockLayout.dropIndex(from: 1, translation: 2 * pitch + 10, count: 5), 3)
        XCTAssertEqual(PinnedDockLayout.dropIndex(from: 1, translation: pitch * 0.4, count: 5), 1)
        XCTAssertEqual(PinnedDockLayout.dropIndex(from: 0, translation: -pitch, count: 5), 0)
        XCTAssertEqual(PinnedDockLayout.dropIndex(from: 3, translation: 9 * pitch, count: 5), 4)

        XCTAssertEqual((0..<5).map { PinnedDockLayout.shift(of: $0, from: 1, to: 3) }, [0, 0, -pitch, -pitch, 0])
        XCTAssertEqual((0..<5).map { PinnedDockLayout.shift(of: $0, from: 3, to: 1) }, [0, pitch, pitch, 0, 0])

        var pins = ["a", "b", "c", "d"]
        pins.move(fromOffsets: IndexSet(integer: 1), toOffset: PinnedDockLayout.moveOffset(from: 1, to: 3))
        XCTAssertEqual(pins, ["a", "c", "d", "b"])
        pins.move(fromOffsets: IndexSet(integer: 3), toOffset: PinnedDockLayout.moveOffset(from: 3, to: 0))
        XCTAssertEqual(pins, ["b", "a", "c", "d"])
    }

    // The list rests at -100 under the large title.
    func testPinsFoldAfterAShortScrollDownAndStandUpOnTheWayBack() {
        var fold = DockFold()
        fold.scrolled(to: -100, top: -100, byPerson: true)
        fold.scrolled(to: -70, top: -100, byPerson: true)
        XCTAssertFalse(fold.isFolded)
        fold.scrolled(to: -60, top: -100, byPerson: true)
        XCTAssertTrue(fold.isFolded)
        // Stopping, or rows arriving, never stands them up.
        fold.scrolled(to: 400, top: -100, byPerson: false)
        XCTAssertTrue(fold.isFolded)
        fold.scrolled(to: 392, top: -100, byPerson: true)
        XCTAssertTrue(fold.isFolded)
        fold.scrolled(to: 385, top: -100, byPerson: true)
        XCTAssertFalse(fold.isFolded)
        fold.scrolled(to: 430, top: -100, byPerson: true)
        XCTAssertTrue(fold.isFolded)
        fold.unfold()
        XCTAssertFalse(fold.isFolded)
        fold.scrolled(to: 900, top: -100, byPerson: true)
        XCTAssertTrue(fold.isFolded)
        fold.scrolled(to: -100, top: -100, byPerson: false)
        XCTAssertFalse(fold.isFolded)
    }

    // Folding shrinks the bar; at the list's end the offset drops to fit, which is no scroll back up.
    func testTheBarFoldingNeverStandsThePinsBackUp() {
        var fold = DockFold()
        fold.scrolled(to: -100, top: -100, bottomInset: 190, byPerson: true)
        fold.scrolled(to: 200, top: -100, bottomInset: 190, byPerson: true)
        XCTAssertTrue(fold.isFolded)
        fold.scrolled(to: 146, top: -100, bottomInset: 86, byPerson: true)
        XCTAssertTrue(fold.isFolded)
        fold.scrolled(to: 130, top: -100, bottomInset: 86, byPerson: true)
        XCTAssertFalse(fold.isFolded, "a real scroll back up still stands them up")
    }

    func testVoiceOverValueNamesUnreadTypingMutedAndBlocked() {
        XCTAssertEqual(PinnedDockLayout.accessibilityValue(unread: 3, isMuted: true, isTyping: false, isBlocked: false), "3 unread, Muted")
        XCTAssertEqual(PinnedDockLayout.accessibilityValue(unread: 0, isMuted: false, isTyping: true, isBlocked: false), "Typing")
        XCTAssertEqual(PinnedDockLayout.accessibilityValue(unread: 0, isMuted: false, isTyping: false, isBlocked: false), "")
    }
}

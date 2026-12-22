import SwiftUI
import UIKit
import XCTest
@testable import HausXMPP

@MainActor
final class TimelinePositionTests: XCTestCase {
    private var window: UIWindow!
    private var controller: ConversationTimelineController!

    override func setUp() async throws {
        controller = ConversationTimelineController()
        window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        // UIKit says so only after its first commit, and nothing counts as seen before the chat is on screen.
        await waitForAppearance(of: controller)
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
        controller = nil
    }

    private var collectionView: UICollectionView { controller.view.subviews.compactMap { $0 as? UICollectionView }.first! }
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>? { collectionView.dataSource as? UICollectionViewDiffableDataSource<Int, String> }

    private func messages(_ range: ClosedRange<Int>) -> [TimelineMessage] {
        range.map { TimelineMessage(id: "m\($0)", body: "Message \($0)" + ($0.isMultiple(of: 7) ? ", long enough to wrap onto a second line of the bubble." : ""),
                                    isOutgoing: $0.isMultiple(of: 3), isStarred: false) }
    }

    private func readerPosition() throws -> (id: String, distance: CGFloat) {
        let path = try XCTUnwrap(collectionView.indexPathsForVisibleItems.sorted().first { dataSource?.itemIdentifier(for: $0) != TimelineItems.loadingEarlierID })
        let id = try XCTUnwrap(dataSource?.itemIdentifier(for: path))
        return (id, try XCTUnwrap(collectionView.layoutAttributesForItem(at: path)).frame.minY - collectionView.contentOffset.y)
    }

    private func distance(of id: String) throws -> CGFloat {
        let path = try XCTUnwrap(dataSource?.indexPath(for: id))
        return try XCTUnwrap(collectionView.layoutAttributesForItem(at: path)).frame.minY - collectionView.contentOffset.y
    }

    private final class ReaderScroll: UIScrollView {
        var fingerDown = false
        var coasting = false
        override var isDragging: Bool { fingerDown }
        override var isDecelerating: Bool { coasting }
    }

    // Concentric with the display corners over the home indicator, 8 above a keyboard, inside a side safe area exactly.
    func testTheComposerFollowsTheDisplayCornersAndTheKeyboard() throws {
        XCTAssertEqual(ComposerGeometry.bottom(safeBottom: 34), 28, "Face ID portrait")
        XCTAssertEqual(ComposerGeometry.bottom(safeBottom: 21), 21, "Face ID landscape")
        XCTAssertEqual(ComposerGeometry.bottom(safeBottom: 0), 8, "home button")
        XCTAssertEqual(ComposerGeometry.bottom(safeBottom: 83), 91, "something else sits at the bottom")
        let down = ComposerGeometry.sides(left: nil, right: nil, overlap: 34, width: 402)
        XCTAssertEqual([down.left, down.right], [28, 28])
        let up = ComposerGeometry.sides(left: nil, right: nil, overlap: 0, width: 402)
        XCTAssertEqual([up.left, up.right], [12, 12])
        let wide = ComposerGeometry.sides(left: nil, right: nil, overlap: 0, width: 440)
        XCTAssertEqual([wide.left, wide.right], [16, 16])
        let homeButton = ComposerGeometry.sides(left: nil, right: nil, overlap: 0, width: 375)
        XCTAssertEqual([homeButton.left, homeButton.right], [12, 12])
        for overlap in [0, 34] as [CGFloat] {
            let landscape = ComposerGeometry.sides(left: 62, right: 62, overlap: overlap, width: 874)
            XCTAssertEqual([landscape.left, landscape.right], [62, 62], "nothing beyond the side safe area")
            let insetHost = ComposerGeometry.sides(left: 0, right: 0, overlap: overlap, width: 750)
            XCTAssertEqual([insetHost.left, insetHost.right], [0, 0], "a view already inside the side safe area adds nothing")
        }
        // A keyboard dismissed by hand eases the sides without a jump.
        let steps = stride(from: 0, through: 34, by: 1).map { ComposerGeometry.sides(left: nil, right: nil, overlap: CGFloat($0), width: 402).left }
        XCTAssertEqual(steps.first, 12)
        XCTAssertEqual(steps.last, 28)
        XCTAssertTrue(zip(steps, steps.dropFirst()).allSatisfy { $1 >= $0 && $1 - $0 <= 1 })

        controller.setComposer(AnyView(Color.clear.frame(height: 44)))
        controller.view.layoutIfNeeded()
        let host = try XCTUnwrap(controller.children.first?.view)
        let safeBottom = controller.view.safeAreaInsets.bottom
        XCTAssertEqual(controller.view.bounds.maxY - host.frame.maxY, ComposerGeometry.bottom(safeBottom: safeBottom), accuracy: 0.5,
                       "with the keyboard down the composer keeps the corner margin, not the safe area plus a gap")
        let side = ComposerGeometry.sideSafeAreas(of: controller.view)
        let jump = try XCTUnwrap(controller.children.last?.view)
        let trailing = ComposerGeometry.sides(left: side.left, right: side.right, overlap: safeBottom, width: controller.view.bounds.width).right
        XCTAssertEqual(controller.view.bounds.maxX - jump.frame.maxX, trailing, accuracy: 0.5, "the jump button lines up with the composer's edge")
    }

    // Opening at the newest message, or any other programmatic move, never pages. The threshold is
    // `TimelineScrollPolicyTests`'; this checks the controller asks with the scrolling view's own position and state.
    func testOnlyTheReadersScrollNearTheTopAsksForOlderMessages() throws {
        var asked = 0
        controller.onReachTop = { asked += 1 }
        controller.update(messages: messages(1...100), onToggleStar: { _ in })
        let top = -collectionView.adjustedContentInset.top
        let bottom = collectionView.contentOffset.y
        XCTAssertGreaterThan(bottom - top, 3000, "the window is several screens tall")
        // UIKit reports a programmatic move to the very top as a scroll, with nobody dragging.
        collectionView.contentOffset.y = top
        XCTAssertEqual(asked, 0)

        let reader = ReaderScroll()
        reader.contentInset = collectionView.adjustedContentInset
        let cases: [(dragging: Bool, decelerating: Bool, offset: CGFloat, asks: Bool, line: UInt)] = [
            (true, false, top + 300, true, #line),
            (false, true, top + 300, true, #line),
            (true, false, top, true, #line),
            (true, false, top + 3000, false, #line),
            (true, false, bottom, false, #line),
            (false, false, top + 300, false, #line),
        ]
        for scroll in cases {
            asked = 0
            reader.fingerDown = scroll.dragging
            reader.coasting = scroll.decelerating
            reader.contentOffset.y = scroll.offset
            collectionView.delegate?.scrollViewDidScroll?(reader)
            XCTAssertEqual(asked, scroll.asks ? 1 : 0, line: scroll.line)
        }
    }

    // The threshold is `TimelineScrollPolicyTests`'; this checks the controller asks with its own position and follow
    // state, and that the button lands on the newest message.
    func testTheJumpButtonShowsUpInHistoryAndReturnsToTheNewestMessage() throws {
        controller.update(messages: messages(1...100), onToggleStar: { _ in })
        XCTAssertFalse(controller.showsJumpToNewest, "a chat opens at its newest message")
        collectionView.contentOffset.y -= 2000
        collectionView.layoutIfNeeded()
        XCTAssertFalse(controller.showsJumpToNewest, "a programmatic move leaves the list following")
        let reader = ReaderScroll()
        reader.fingerDown = true
        collectionView.delegate?.scrollViewDidScroll?(reader)
        XCTAssertTrue(controller.showsJumpToNewest, "the reader scrolled into history")

        controller.jumpToNewest()
        let bottom = collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom
        XCTAssertEqual(collectionView.contentOffset.y, bottom, accuracy: 0.5)
        XCTAssertFalse(controller.showsJumpToNewest)
        let newest = try XCTUnwrap(dataSource?.indexPath(for: "m100"))
        XCTAssertTrue(collectionView.indexPathsForVisibleItems.contains(newest))
    }

    private func unread(from id: String, count: Int) -> OpenChatUnread {
        let unread = OpenChatUnread()
        unread.opened(firstUnread: id, count: count)
        return unread
    }

    private var bottomOffset: CGFloat { collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom }

    // As SwiftUI pushes a chat: its rows are in before the view has a size, and the bars and the composer come last.
    func testAChatOpensAtItsUnreadDividerAndReadsOnlyWhatIsOnScreen() async throws {
        var displayed: [String] = []
        controller = ConversationTimelineController()
        controller.unread = unread(from: "m50", count: 51)
        controller.update(messages: messages(1...100), onToggleStar: { _ in }, onDisplayed: { displayed.append($0) })
        window.rootViewController = controller
        controller.view.layoutIfNeeded()
        controller.setComposer(AnyView(Color.clear.frame(height: 44)))
        controller.additionalSafeAreaInsets.top = 60
        controller.view.layoutIfNeeded()
        XCTAssertEqual(try distance(of: "m50"), collectionView.adjustedContentInset.top, accuracy: 0.5)
        XCTAssertEqual(displayed, [], "the chat is not on screen yet")

        await waitForAppearance(of: controller)
        XCTAssertTrue(controller.showsJumpToNewest, "unread messages are below")
        let read = try XCTUnwrap(displayed.last)
        let frame = try XCTUnwrap(dataSource?.indexPath(for: read).flatMap { collectionView.layoutAttributesForItem(at: $0) }).frame
        let end = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        XCTAssertLessThanOrEqual(frame.maxY, end + 0.5, "\(read) ends on screen")
        XCTAssertGreaterThan(frame.maxY, end - 200, "\(read) is among the last on screen")
    }

    func testAChatWhoseUnreadMessagesFitOpensAtTheNewest() {
        controller.unread = unread(from: "m98", count: 3)
        controller.update(messages: messages(1...100), onToggleStar: { _ in })
        XCTAssertEqual(collectionView.contentOffset.y, bottomOffset, accuracy: 0.5)
        XCTAssertFalse(controller.showsJumpToNewest)
    }

    func testMessagesThatCameInWhileAwayAreNotJumpedPast() throws {
        controller.unread = OpenChatUnread()
        controller.update(messages: messages(1...60), onToggleStar: { _ in })
        controller.unread = unread(from: "m61", count: 40)
        let arrived = (61...100).map { TimelineMessage(id: "m\($0)", body: "While away \($0)", isOutgoing: false, isStarred: false) }
        controller.update(messages: messages(1...60) + arrived, onToggleStar: { _ in })
        XCTAssertEqual(try distance(of: "m61"), collectionView.adjustedContentInset.top, accuracy: 0.5)
        XCTAssertTrue(controller.showsJumpToNewest)
        controller.additionalSafeAreaInsets.bottom = 40
        controller.view.layoutIfNeeded()
        XCTAssertLessThan(collectionView.contentOffset.y, bottomOffset - 500, "a layout change does not take the list to the newest")
    }

    // The divider's row is at the top, with less than the follow distance left below.
    func testAnUpdateWithNoArrivalKeepsAListThatStoppedJustShortOfTheNewest() async throws {
        let unread = unread(from: "m70", count: 31)
        controller = ConversationTimelineController()
        controller.unread = unread
        controller.update(messages: messages(1...100), onToggleStar: { _ in })
        window.rootViewController = controller
        controller.view.layoutIfNeeded()
        // The first resize also changes the safe area.
        for _ in 0..<2 {
            window.frame.size.height += bottomOffset - collectionView.contentOffset.y - 40
            controller.view.layoutIfNeeded()
        }
        await waitForAppearance(of: controller)
        XCTAssertEqual(bottomOffset - collectionView.contentOffset.y, 40, accuracy: 1)
        // Once the catch-up is over, the divider no longer holds the list.
        _ = unread.setReading(true, newestReceived: nil)
        for _ in 0..<2 {
            unread.loaded(.init(asked: "m70", oldest: "m70", firstUnread: "m70", newestReceived: nil, catchUp: .finished, uptime: .zero))
        }
        XCTAssertFalse(unread.holdsNewest)
        var starred = messages(1...100)
        starred[89] = TimelineMessage(id: "m90", body: starred[89].body, isOutgoing: starred[89].isOutgoing, isStarred: true)
        controller.update(messages: starred, onToggleStar: { _ in })
        XCTAssertEqual(try distance(of: "m70"), collectionView.adjustedContentInset.top, accuracy: 0.5)
    }

    func testAnArrivalCountsAsSeenOnlyOnceItHasSlidIn() async {
        var displayed: [String] = []
        let arrived = expectation(description: "m101 is seen")
        controller.unread = OpenChatUnread()
        controller.update(messages: messages(1...100), onToggleStar: { _ in }, onDisplayed: { displayed.append($0) })
        displayed = []
        controller.update(messages: messages(1...101), onToggleStar: { _ in }, onDisplayed: {
            displayed.append($0)
            if $0 == "m101" { arrived.fulfill() }
        })
        XCTAssertFalse(displayed.contains("m101"), "still below the screen")
        arrived.assertForOverFulfill = false
        await fulfillment(of: [arrived], timeout: 10)
    }

    func testLeavingAFilterReturnsToTheReadersPlace() throws {
        var displayed: [String] = []
        func show(_ range: ClosedRange<Int>, filtered: Bool) {
            controller.unread = filtered ? nil : whole
            controller.update(messages: messages(range), onToggleStar: { _ in }, onDisplayed: { displayed.append($0) })
        }
        let whole = unread(from: "m50", count: 51)
        func raiseKeyboard(_ height: CGFloat) {
            controller.additionalSafeAreaInsets.bottom = height
            controller.view.layoutIfNeeded()
        }
        show(1...100, filtered: false)
        raiseKeyboard(300)
        show(20...22, filtered: true)
        raiseKeyboard(0)
        displayed = []
        show(1...100, filtered: false)
        XCTAssertEqual(try distance(of: "m50"), collectionView.adjustedContentInset.top, accuracy: 0.5)
        XCTAssertFalse(displayed.contains("m100"), "the newest was never on screen")
    }

    func testTheJumpButtonStopsAtTheDividerAndThenGoesToTheNewest() throws {
        controller.unread = unread(from: "m50", count: 51)
        controller.update(messages: messages(1...100), onToggleStar: { _ in })
        collectionView.contentOffset.y = 300
        collectionView.layoutIfNeeded()
        controller.jumpToNewest()
        XCTAssertEqual(try distance(of: "m50"), collectionView.adjustedContentInset.top, accuracy: 0.5)
        XCTAssertTrue(controller.showsJumpToNewest)
        controller.jumpToNewest()
        XCTAssertEqual(collectionView.contentOffset.y, bottomOffset, accuracy: 0.5)
        XCTAssertFalse(controller.showsJumpToNewest)
    }

    // While a sheet covers the chat nothing counts as read; what is on screen when it closes does.
    func testNothingCountsAsDisplayedWhileTheChatIsCovered() throws {
        var displayed: Set<String> = []
        var shown = messages(1...3)
        let show = { self.controller.update(messages: shown, onToggleStar: { _ in }, onDisplayed: { displayed.insert($0) }) }
        show()
        collectionView.layoutIfNeeded()
        XCTAssertTrue(displayed.contains("m2"), "received messages on screen are displayed")

        controller.setCovered(true)
        displayed = []
        shown.append(TimelineMessage(id: "arrived", body: "While the details were open", isOutgoing: false, isStarred: false))
        show()
        collectionView.layoutIfNeeded()
        let arrived = try XCTUnwrap(dataSource?.indexPath(for: "arrived"))
        XCTAssertTrue(collectionView.indexPathsForVisibleItems.contains(arrived))
        XCTAssertTrue(displayed.isEmpty, "\(displayed)")

        controller.setCovered(false)
        XCTAssertTrue(displayed.contains("arrived"))
        XCTAssertFalse(displayed.contains("m3"), "an own message is never marked")
    }

    func testNothingCountsAsDisplayedWhileTheMediaGalleryIsOpen() throws {
        var displayed: Set<String> = []
        var shown = messages(1...3)
        let show = { self.controller.update(messages: shown, onToggleStar: { _ in }, onDisplayed: { displayed.insert($0) }) }
        show()
        collectionView.layoutIfNeeded()

        controller.galleryCovers = true
        displayed = []
        shown.append(TimelineMessage(id: "arrived", body: "While the gallery was open", isOutgoing: false, isStarred: false))
        show()
        collectionView.layoutIfNeeded()
        let arrived = try XCTUnwrap(dataSource?.indexPath(for: "arrived"))
        XCTAssertTrue(collectionView.indexPathsForVisibleItems.contains(arrived))
        XCTAssertTrue(displayed.isEmpty, "\(displayed)")

        controller.galleryCovers = false
        XCTAssertTrue(displayed.contains("arrived"))
    }

    func testOnlyAnOwnSendReturnsFromHistoryToTheNewestMessage() throws {
        var shown = messages(1...100)
        controller.update(messages: shown, onToggleStar: { _ in })
        collectionView.contentOffset.y = 300
        collectionView.layoutIfNeeded()
        let before = try readerPosition()

        // A peer's message arriving while the reader is up in history leaves them where they are.
        shown.append(TimelineMessage(id: "incoming", body: "From the peer", isOutgoing: false, isStarred: false))
        controller.update(messages: shown, onToggleStar: { _ in })
        XCTAssertEqual(try distance(of: before.id), before.distance, accuracy: 0.5)

        shown.append(TimelineMessage(id: "sent", body: "Back to the bottom", isOutgoing: true, isStarred: false))
        controller.update(messages: shown, onToggleStar: { _ in })
        collectionView.layoutIfNeeded()
        let sent = try XCTUnwrap(dataSource?.indexPath(for: "sent"))
        XCTAssertTrue(collectionView.indexPathsForVisibleItems.contains(sent), "sending returns to the newest message")
    }

    // Our fetch lands after the bubble is on screen; the card grows it, but the reader's message stays put and a chat
    // resting on its newest message stays there.
    func testALateLinkCardKeepsTheReaderWhereTheyWere() throws {
        var shown = messages(1...100)
        controller.update(messages: shown, onToggleStar: { _ in })
        collectionView.contentOffset.y = 300
        collectionView.layoutIfNeeded()
        let before = try readerPosition()
        let card = TimelineLinkPreview(url: URL(string: "https://example.org/a")!, host: "example.org", title: "A title", summary: nil,
                                       image: nil, variant: .large, imageAspectRatio: 1.91)
        // On the message the reader is on, and on one below it that is also on screen.
        let anchor = try XCTUnwrap(shown.firstIndex { $0.id == before.id })
        for index in [anchor, anchor + 2] { shown[index].linkPreview = card }
        let grown = try XCTUnwrap(dataSource?.indexPath(for: shown[anchor + 2].id))
        XCTAssertTrue(collectionView.indexPathsForVisibleItems.contains(grown))
        let height = try XCTUnwrap(collectionView.layoutAttributesForItem(at: grown)).frame.height
        controller.update(messages: shown, onToggleStar: { _ in })
        collectionView.layoutIfNeeded()
        XCTAssertGreaterThan(try XCTUnwrap(collectionView.layoutAttributesForItem(at: grown)).frame.height, height + 100, "the card is in the bubble")
        XCTAssertEqual(try distance(of: before.id), before.distance, accuracy: 0.5)

        // Resting on the newest message: a card for it keeps the list on it.
        controller.update(messages: shown + [TimelineMessage(id: "sent", body: "example.org/a", isOutgoing: true, isStarred: false)], onToggleStar: { _ in })
        collectionView.layoutIfNeeded()
        var newest = TimelineMessage(id: "sent", body: "example.org/a", isOutgoing: true, isStarred: false)
        newest.linkPreview = card
        controller.update(messages: shown + [newest], onToggleStar: { _ in })
        collectionView.layoutIfNeeded()
        let bottom = collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom
        XCTAssertEqual(collectionView.contentOffset.y, bottom, accuracy: 0.5)
    }

    func testHeaderComesAndGoesAboveTheOldestMessageWithoutMovingTheReader() throws {
        controller.update(messages: messages(1...100), onToggleStar: { _ in })
        // Near the top of the loaded window, where reaching the top starts a backfill.
        collectionView.contentOffset.y = 300
        collectionView.layoutIfNeeded()
        let before = try readerPosition()

        controller.update(messages: messages(1...100), loadingEarlier: true, onToggleStar: { _ in })
        XCTAssertEqual(dataSource?.snapshot().itemIdentifiers.first, TimelineItems.loadingEarlierID)
        XCTAssertEqual(collectionView.numberOfItems(inSection: 0), 101)
        XCTAssertEqual(try distance(of: before.id), before.distance, accuracy: 0.5)

        // The committed page arrives while the cell still shows, then the backfill ends.
        controller.update(messages: messages(-99...100), loadingEarlier: true, onToggleStar: { _ in })
        XCTAssertEqual(dataSource?.snapshot().itemIdentifiers.prefix(2), [TimelineItems.loadingEarlierID, "m-99"])
        XCTAssertEqual(try distance(of: before.id), before.distance, accuracy: 0.5)
        controller.update(messages: messages(-99...100), onToggleStar: { _ in })
        XCTAssertNil(dataSource?.indexPath(for: TimelineItems.loadingEarlierID))
        XCTAssertEqual(try distance(of: before.id), before.distance, accuracy: 0.5)
    }

    func testHeaderAtTheVeryTopLeavesTheReaderAtTheTopOrOnTheSameMessage() throws {
        controller.update(messages: messages(1...100), loadingEarlier: true, onToggleStar: { _ in })
        // Scrolled all the way up: the loading cell itself is the first visible item.
        let top = -collectionView.adjustedContentInset.top
        collectionView.contentOffset.y = top
        collectionView.layoutIfNeeded()
        let first = try XCTUnwrap(collectionView.indexPathsForVisibleItems.sorted().first)
        XCTAssertEqual(dataSource?.itemIdentifier(for: first), TimelineItems.loadingEarlierID)
        XCTAssertEqual(try readerPosition().id, "m1")

        // A committed page lands under the cell: the reader stays on m1 and the new history is above, off screen.
        let before = try distance(of: "m1")
        controller.update(messages: messages(-99...100), loadingEarlier: true, onToggleStar: { _ in })
        XCTAssertEqual(try distance(of: "m1"), before, accuracy: 0.5)

        // A backfill that brought nothing for this chat ends while the cell is on screen: nothing is above the oldest
        // message any more, so the list rests at its top instead of leaving a blank gap.
        controller.update(messages: messages(1...100), loadingEarlier: true, onToggleStar: { _ in })
        collectionView.contentOffset.y = top
        collectionView.layoutIfNeeded()
        controller.update(messages: messages(1...100), onToggleStar: { _ in })
        XCTAssertEqual(collectionView.contentOffset.y, top, accuracy: 0.5)
        XCTAssertEqual(dataSource?.snapshot().itemIdentifiers.first, "m1")
    }
}

// The window forwards appearance after its first commit. A child observes the same transition as the timeline.
private final class AppearanceProbe: UIViewController {
    let appeared = XCTestExpectation(description: "timeline appeared")

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared.fulfill()
    }
}

extension XCTestCase {
    @MainActor func waitForAppearance(of controller: ConversationTimelineController) async {
        let probe = AppearanceProbe()
        controller.addChild(probe)
        probe.view.frame = .zero
        controller.view.addSubview(probe.view)
        probe.didMove(toParent: controller)
        await fulfillment(of: [probe.appeared], timeout: 30)
        probe.willMove(toParent: nil)
        probe.view.removeFromSuperview()
        probe.removeFromParent()
    }
}

extension TimelinePositionTests {
    // Pages added and dropped at either end, and a list that ends before the newest message.
    func testAWindowUpInTheChatMovesUnderTheReader() throws {
        var newest = 0
        controller.onShowNewest = { newest += 1 }
        func show(_ range: ClosedRange<Int>, serial: Int = 1, at place: TimelineListing.Place = .opening, hasNewer: Bool) {
            controller.update(messages: messages(range), listing: .init(id: .init(serial: serial), place: place, hasNewer: hasNewer), onToggleStar: { _ in })
            collectionView.layoutIfNeeded()
        }
        show(901...1000, hasNewer: false)
        show(100...300, serial: 2, at: .message("m200"), hasNewer: true)
        let opened = try distance(of: "m200")
        XCTAssertTrue((0...collectionView.bounds.height).contains(opened), "\(opened)")
        XCTAssertTrue(controller.showsJumpToNewest)
        for range in [1...250, 150...400] {
            show(range, serial: 2, at: .message("m200"), hasNewer: true)
            XCTAssertEqual(try distance(of: "m200"), opened, accuracy: 0.5)
        }
        controller.jumpToNewest()
        XCTAssertEqual(newest, 1, "the newest is not loaded, so it is asked for")
        show(901...1001, serial: 3, at: .newest, hasNewer: false)
        XCTAssertEqual(collectionView.contentOffset.y, bottomOffset, accuracy: 0.5)
        XCTAssertFalse(controller.showsJumpToNewest)
    }
}

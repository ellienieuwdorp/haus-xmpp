import XCTest
@testable import HausXMPP

// The decisions alone; `TimelinePositionTests` and `TimelineOffsetTests` check the iPhone's controller applies them.
final class TimelineScrollPolicyTests: XCTestCase {
    private typealias Update = TimelineScrollPolicy.Update

    private func rows(_ ids: [String], outgoing: Set<String> = []) -> [TimelineRow] {
        TimelineItems.rows(for: ids.map { TimelineMessage(id: $0, body: $0, isOutgoing: outgoing.contains($0), isStarred: false) })
    }

    private func update(from tail: String?, to ids: [String], outgoing: Set<String> = [], nearBottom: Bool, typingChanged: Bool = false,
                        typingLeft: Bool = false, canAnimate: Bool = true) -> Update {
        Update(previousTailID: tail, rows: rows(ids, outgoing: outgoing), wasNearBottom: nearBottom,
               typingChanged: typingChanged, typingLeft: typingLeft, canAnimate: canAnimate)
    }

    func testTheVisiblePartOfABubbleStaysBetweenTheBarsAndTheComposer() {
        let viewport = TimelineViewport(offset: 0, height: 800, contentHeight: 4000, insetTop: 100, insetBottom: 80)
        func visible(_ range: ClosedRange<CGFloat>) -> ClosedRange<CGFloat> {
            let part = viewport.visiblePart(of: CGRect(x: 16, y: range.lowerBound, width: 200, height: range.upperBound - range.lowerBound))
            return part.minY...part.maxY
        }
        XCTAssertEqual(visible(300...360), 300...360)
        XCTAssertEqual(visible(60...140), 100...140, "partly under the navigation bar")
        XCTAssertEqual(visible(-500...1500), 100...720, "taller than the screen")
        XCTAssertEqual(visible(900...960), 720...720, "below the composer's top edge")
    }

    func testARowIsReadOnceItEndsOnScreenOrReachesTheUpperHalf() {
        XCTAssertTrue(TimelineScrollPolicy.reads((540, 600), visibleHeight: 600))
        XCTAssertFalse(TimelineScrollPolicy.reads((590, 650), visibleHeight: 600), "only its top edge shows")
        XCTAssertTrue(TimelineScrollPolicy.reads((200, 1500), visibleHeight: 600), "taller than the screen")
    }

    func testEachUpdateFollowsTheBottomOnlyWhenTheReaderWasThereOrSent() {
        let cases: [(update: Update, placement: Update.Placement, follows: Bool, line: UInt)] = [
            // A chat opens at its newest message, wherever the list was.
            (update(from: nil, to: ["a", "b"], nearBottom: false), .newestAtOnce, true, #line),
            // A peer's message at the tail slides in for a reader at the bottom, and jumps when nothing may animate.
            (update(from: "b", to: ["a", "b", "c"], nearBottom: true), .slideToNewest, true, #line),
            (update(from: "b", to: ["a", "b", "c"], nearBottom: true, canAnimate: false), .followNewest, true, #line),
            // Up in history the reader stays put, unless the new message is their own.
            (update(from: "b", to: ["a", "b", "c"], nearBottom: false), .keepAnchor, false, #line),
            (update(from: "b", to: ["a", "b", "c"], outgoing: ["c"], nearBottom: false), .followNewest, true, #line),
            // An older page arriving at the top is not an arrival, even for a reader at the bottom.
            (update(from: "b", to: ["y", "z", "a", "b"], nearBottom: false), .keepAnchor, false, #line),
            (update(from: "b", to: ["y", "z", "a", "b"], nearBottom: true), .followNewest, true, #line),
            // The loaded window is the newest N: its head drops as the tail grows, and that is still an arrival.
            (update(from: "c", to: ["b", "c", "d"], nearBottom: true), .slideToNewest, true, #line),
            // Typing coming or going at the tail moves like a message.
            (update(from: "b", to: ["a", "b"], nearBottom: true, typingChanged: true), .slideToNewest, true, #line),
            // A status tick or star changes no position.
            (update(from: "b", to: ["a", "b"], nearBottom: false), .keepAnchor, false, #line),
            // The previous newest message is gone (another chat's window): nothing counts as appended.
            (update(from: "gone", to: ["a", "b"], outgoing: ["b"], nearBottom: false), .keepAnchor, false, #line),
        ]
        for (update, placement, follows, line) in cases {
            XCTAssertEqual(update.placement, placement, line: line)
            XCTAssertEqual(update.follows, follows, line: line)
        }
    }

    // The bubble leaving clamps the offset during the apply; a message arriving meanwhile slides from where it is left.
    func testTheTypingBubbleLeavingSlidesFromThePreviousOffset() {
        XCTAssertTrue(update(from: "b", to: ["a", "b"], nearBottom: true, typingChanged: true, typingLeft: true).slidesFromPreviousOffset)
        XCTAssertFalse(update(from: "b", to: ["a", "b", "c"], nearBottom: true, typingChanged: true, typingLeft: true).slidesFromPreviousOffset)
    }

    func testAReaderLeftInHistoryFollowsAgainOnceBackNearTheBottom() {
        let stayed = update(from: "b", to: ["a", "b", "c"], nearBottom: false)
        XCTAssertFalse(stayed.followsAfterwards(distanceFromBottom: 80))
        XCTAssertTrue(stayed.followsAfterwards(distanceFromBottom: 79))
    }

    // `unreadTop` and `distanceFromBottom` are what the laid-out list measures before it moves.
    func testTheListStopsAtTheUnreadDividerInsteadOfPassingIt() {
        func plan(from tail: String?, to ids: [String], outgoing: Set<String> = [], holds: Bool) -> Update {
            let messages = ids.map { TimelineMessage(id: $0, body: $0, isOutgoing: outgoing.contains($0), isStarred: false) }
            return Update(previousTailID: tail, rows: TimelineItems.rows(for: messages, firstUnreadID: "u"), wasNearBottom: true,
                          typingChanged: false, typingLeft: false, canAnimate: true, holdsNewest: holds)
        }
        let opening = plan(from: nil, to: ["a", "u", "z"], holds: true)
        XCTAssertEqual(opening.travel(unreadTop: -900, distanceFromBottom: 0), -900, "more than a screen of unread opens at the divider")
        XCTAssertEqual(opening.travel(unreadTop: 300, distanceFromBottom: 0), 0, "a short batch opens at the newest")
        let returning = plan(from: "a", to: ["a", "u", "z"], holds: true)
        XCTAssertEqual(returning.travel(unreadTop: 600, distanceFromBottom: 2000), 600)
        XCTAssertFalse(returning.followsAfterwards(distanceFromBottom: 40), "the next layout must not close the gap")
        XCTAssertEqual(returning.travel(unreadTop: 600, distanceFromBottom: 150), 150)
        XCTAssertEqual(returning.travel(unreadTop: -50, distanceFromBottom: 150), 150, "the reader had gone past it")
        // A live conversation, and the reader's own message, go to the newest.
        XCTAssertEqual(plan(from: "a", to: ["a", "u", "z"], holds: false).travel(unreadTop: 600, distanceFromBottom: 2000), 2000)
        XCTAssertEqual(plan(from: "a", to: ["a", "u", "z"], outgoing: ["z"], holds: true).travel(unreadTop: 600, distanceFromBottom: 2000), 2000)
    }

    func testTheJumpButtonShowsForUnreadBelowAndStopsAtADividerStillBelowTheScreen() {
        XCTAssertTrue(TimelineScrollPolicy.showsJumpToNewest(distanceFromBottom: 40, viewportHeight: 700, hasUnread: true))
        XCTAssertFalse(TimelineScrollPolicy.showsJumpToNewest(distanceFromBottom: 0, viewportHeight: 700, hasUnread: true))
        XCTAssertEqual(TimelineScrollPolicy.jumpTarget(unreadTop: 700, visibleHeight: 700), .unread)
        XCTAssertEqual(TimelineScrollPolicy.jumpTarget(unreadTop: 300, visibleHeight: 700), .newest)
        XCTAssertEqual(TimelineScrollPolicy.jumpTarget(unreadTop: -300, visibleHeight: 700), .newest)
        XCTAssertEqual(TimelineScrollPolicy.jumpTarget(unreadTop: nil, visibleHeight: 700), .newest)
    }

    func testTheUnreadDividerStartsARun() {
        let messages = ["a", "b", "c"].map { TimelineMessage(id: $0, body: $0, isOutgoing: false, isStarred: false) }
        let rows = TimelineItems.rows(for: messages, firstUnreadID: "b")
        XCTAssertEqual(rows.map(\.showsUnreadDivider), [false, true, false])
        XCTAssertEqual(rows.map(\.startsRun), [true, true, false])
        XCTAssertEqual(rows.map(\.endsRun), [true, false, true])
    }

    func testOlderHistoryIsAskedForAFewScreensBeforeTheOldestMessage() {
        // Measured from the top inset: at offset -100 the oldest loaded message sits right under a 100 pt bar.
        func asks(atOffset offset: CGFloat) -> Bool {
            TimelineScrollPolicy.requestsOlderHistory(in: TimelineViewport(offset: offset, height: 800, contentHeight: 20_000, insetTop: 100, insetBottom: 60))
        }
        XCTAssertTrue(asks(atOffset: -100))
        XCTAssertTrue(asks(atOffset: 1099))
        XCTAssertFalse(asks(atOffset: 1100))
    }

    func testTheViewportClampsToItsContentAndKnowsTheBottom() {
        let viewport = TimelineViewport(offset: 900, height: 800, contentHeight: 2000, insetTop: 100, insetBottom: 60)
        XCTAssertEqual(viewport.clamped(-500), -100)
        XCTAssertEqual(viewport.clamped(.greatestFiniteMagnitude), 1260)
        XCTAssertFalse(viewport.isNearBottom, "360 pt above the end")
        XCTAssertTrue(TimelineViewport(offset: 1181, height: 800, contentHeight: 2000, insetTop: 100, insetBottom: 60).isNearBottom)
        XCTAssertEqual(TimelineViewport(offset: 0, height: 800, contentHeight: 300, insetTop: 100, insetBottom: 60).clamped(400), -100)
        XCTAssertFalse(TimelineScrollPolicy.canAnchor(on: TimelineItems.loadingEarlierID))
        XCTAssertTrue(TimelineScrollPolicy.canAnchor(on: "m1"))
    }

    func testItemsListTheLoadingCellMessagesAndTypingInOrder() {
        let rows = TimelineItems.rows(for: ["a", "b", "a"].map { TimelineMessage(id: $0, body: $0, isOutgoing: false, isStarred: false) })
        XCTAssertEqual(TimelineItems.identifiers(rows: rows, loadingEarlier: true, typing: true),
                       [TimelineItems.loadingEarlierID, "a", "b", TimelineItems.typingID])
        XCTAssertEqual(TimelineItems.identifiers(rows: rows, loadingEarlier: false, typing: false), ["a", "b"])
    }

    // The iPhone's viewport runs under the bars and the composer; half of what lies between them is the threshold.
    func testTheIPhoneJumpButtonMeasuresBetweenTheBarsAndWaitsWhileTheListFollows() {
        func viewport(offset: CGFloat) -> TimelineViewport {
            TimelineViewport(offset: offset, height: 874, contentHeight: 5000, insetTop: 120, insetBottom: 54)
        }
        let bottom = viewport(offset: 0).maximumOffset
        XCTAssertEqual(viewport(offset: bottom).visibleHeight, 700)
        XCTAssertEqual(viewport(offset: bottom - 351).distanceFromBottom, 351)
        XCTAssertFalse(TimelineScrollPolicy.showsJumpToNewest(in: viewport(offset: bottom), followsBottom: false))
        XCTAssertFalse(TimelineScrollPolicy.showsJumpToNewest(in: viewport(offset: bottom - 350), followsBottom: false))
        XCTAssertTrue(TimelineScrollPolicy.showsJumpToNewest(in: viewport(offset: bottom - 351), followsBottom: false))
        XCTAssertFalse(TimelineScrollPolicy.showsJumpToNewest(in: viewport(offset: bottom - 351), followsBottom: true), "a slide to the newest is under way")
        XCTAssertTrue(TimelineScrollPolicy.showsJumpToNewest(in: viewport(offset: -120), followsBottom: false), "the top of a long window")
    }
}

final class DesktopTimelineScrollPolicyTests: XCTestCase {
    private typealias Policy = TimelineScrollPolicy
    private typealias Placed = TimelineScrollPolicy.PlacedRow

    func testThePagingLeadGrowsWithTheViewport() {
        XCTAssertEqual(Policy.olderHistoryLead(viewportHeight: 400), 1200)
        XCTAssertEqual(Policy.olderHistoryLead(viewportHeight: 900), 1800)
    }

    func testOlderHistoryIsAskedOneRequestAtATimeWhileTheReaderIsInTheLead() {
        var requests = Policy.OlderHistoryRequests()
        XCTAssertFalse(requests.shouldRequest(oldestID: "m100", distanceFromTop: 0, viewportHeight: 700, byReader: false))
        XCTAssertTrue(requests.shouldRequest(oldestID: "m100", distanceFromTop: 1300, viewportHeight: 700, byReader: true))
        XCTAssertFalse(requests.shouldRequest(oldestID: "m100", distanceFromTop: 600, viewportHeight: 700, byReader: true))
        XCTAssertFalse(requests.finished(oldestID: "m50", broughtOlder: true, mayBringMore: true))
        XCTAssertTrue(requests.shouldRequest(oldestID: "m50", distanceFromTop: 900, viewportHeight: 700, byReader: true))
        var empty = Policy.OlderHistoryRequests()
        XCTAssertFalse(empty.shouldRequest(oldestID: nil, distanceFromTop: 0, viewportHeight: 700, byReader: true))
    }

    // An empty window may still have archive pages behind it, so the request repeats once at once.
    func testARequestThatBroughtNothingButMayBringMoreIsRepeatedOnce() {
        var requests = Policy.OlderHistoryRequests()
        XCTAssertTrue(requests.shouldRequest(oldestID: "m1", distanceFromTop: 0, viewportHeight: 700, byReader: true))
        XCTAssertTrue(requests.finished(oldestID: "m1", broughtOlder: false, mayBringMore: true))
        XCTAssertFalse(requests.shouldRequest(oldestID: "m1", distanceFromTop: 0, viewportHeight: 700, byReader: true), "still in flight")
        XCTAssertFalse(requests.finished(oldestID: "m1", broughtOlder: false, mayBringMore: true))
        XCTAssertTrue(requests.shouldRequest(oldestID: "m1", distanceFromTop: 0, viewportHeight: 700, byReader: true))
    }

    // Leaving the lead and coming back gives an archive that failed earlier another try.
    func testExhaustedHistoryIsAskedAgainOnlyAfterLeavingTheLead() {
        var requests = Policy.OlderHistoryRequests()
        XCTAssertTrue(requests.shouldRequest(oldestID: "m1", distanceFromTop: 0, viewportHeight: 700, byReader: true))
        XCTAssertFalse(requests.finished(oldestID: "m1", broughtOlder: false, mayBringMore: false))
        XCTAssertFalse(requests.shouldRequest(oldestID: "m1", distanceFromTop: 0, viewportHeight: 700, byReader: true))
        XCTAssertFalse(requests.shouldRequest(oldestID: "m1", distanceFromTop: 1500, viewportHeight: 700, byReader: true))
        XCTAssertTrue(requests.shouldRequest(oldestID: "m1", distanceFromTop: 1000, viewportHeight: 700, byReader: true))
    }

    func testTheJumpButtonShowsOnceHalfAScreenAboveTheNewest() {
        XCTAssertFalse(Policy.showsJumpToNewest(distanceFromBottom: 0, viewportHeight: 700))
        XCTAssertFalse(Policy.showsJumpToNewest(distanceFromBottom: 350, viewportHeight: 700))
        XCTAssertTrue(Policy.showsJumpToNewest(distanceFromBottom: 351, viewportHeight: 700))
        XCTAssertFalse(Policy.showsJumpToNewest(distanceFromBottom: 70, viewportHeight: 100))
    }

    func testTheReaderIsTheFirstMessageWhoseTopIsOnScreen() {
        let rows = [Placed(id: TimelineItems.loadingEarlierID, index: -1, top: 10, bottom: 54, dayHeader: nil),
                    Placed(id: "a", index: 0, top: -30, bottom: 20, dayHeader: nil),
                    Placed(id: "b", index: 1, top: 20, bottom: 70, dayHeader: nil)]
        XCTAssertEqual(Policy.readerRow(rows, visibleTop: 0, visibleBottom: 700)?.id, "b")
        XCTAssertNil(Policy.readerRow(Array(rows.prefix(1)), visibleTop: 0, visibleBottom: 700))
    }

    func testTheReaderInsideATallMessageIsThatMessage() {
        let rows = [Placed(id: "a", index: 0, top: -900, bottom: -200, dayHeader: nil),
                    Placed(id: "b", index: 1, top: -200, bottom: 1200, dayHeader: nil),
                    Placed(id: "c", index: 2, top: 1200, bottom: 1260, dayHeader: nil)]
        XCTAssertEqual(Policy.readerRow(rows, visibleTop: 0, visibleBottom: 600), rows[1])
    }

    func testPlacementAnchorsAndTheirReach() throws {
        let y = try XCTUnwrap(Policy.anchorY(placingTopAt: 120, rowHeight: 60, frameHeight: 700))
        XCTAssertEqual(y * (700 - 60), 120, accuracy: 0.001)
        XCTAssertNil(Policy.anchorY(placingTopAt: 0, rowHeight: 700, frameHeight: 700))
        XCTAssertEqual(Policy.reachableTop(-40, rowHeight: 60, frameHeight: 700), 0)
        XCTAssertEqual(Policy.reachableTop(680, rowHeight: 60, frameHeight: 700), 640)
        XCTAssertEqual(Policy.reachableTop(300, rowHeight: 60, frameHeight: 700), 300)
        XCTAssertEqual(Policy.reachableTop(50, rowHeight: 900, frameHeight: 700), 0)
        XCTAssertEqual(Policy.reachableTop(-500, rowHeight: 900, frameHeight: 700), -200)
    }

    // Below a message taller than the screen, a scroll to the short row under it could move only a few points.
    func testAScrollStepGoesThroughTheRowThatCarriesItFurthest() throws {
        let tall = Placed(id: "tall", index: 0, top: -2450, bottom: 550, dayHeader: nil)
        let short = Placed(id: "short", index: 1, top: 550, bottom: 600, dayHeader: nil)
        let up = try XCTUnwrap(Policy.scrollStep([tall, short], by: 560, frameHeight: 600))
        XCTAssertEqual(up.row, tall)
        XCTAssertEqual(up.top, -1890)
        let down = try XCTUnwrap(Policy.scrollStep([tall, short], by: -560, frameHeight: 600))
        XCTAssertEqual(down.row, short)
        XCTAssertEqual(down.top, 0)
        let above = Placed(id: "above", index: 0, top: -1500, bottom: -1450, dayHeader: nil)
        XCTAssertNil(Policy.scrollStep([above], by: 560, frameHeight: 600))
    }

    func testAMovePastTheLaidOutRowsLandsOnTheRowItBringsToTheTopEdge() {
        // Rows 80 to 95 laid out, 50 pt each, row 82 at the top edge of a 600 pt frame; row 79 is 120 pt.
        let laidOut = (80...95).map { Placed(id: "m\($0)", index: $0, top: CGFloat($0 - 82) * 50, bottom: CGFloat($0 - 81) * 50, dayHeader: nil) }
        func landing(_ delta: CGFloat, rowCount: Int = 200) -> Policy.Landing? {
            Policy.landing(laidOut, by: delta, frameHeight: 600, rowCount: rowCount, lead: 12, tail: 12) { $0 == 79 ? 120 : 50 }
        }
        // Row 24 is 2,970 pt above the top edge (row 79 is 70 pt taller), so 3,000 pt bring it to 30.
        XCTAssertEqual(landing(3000), .row(index: 24, top: 30))
        XCTAssertEqual(landing(4175), .row(index: 0, top: 5))
        XCTAssertEqual(landing(10_000), .start)
        // Row 142 is 3,000 pt below the top edge.
        XCTAssertEqual(landing(-3000), .row(index: 142, top: 0))
        XCTAssertEqual(landing(-3000, rowCount: 150), .end)
        XCTAssertEqual(landing(-3000, rowCount: 140), .end)
        XCTAssertNil(landing(100))
        XCTAssertNil(landing(-300))
    }

    // With no row starting on screen, landing on the row below the tall message could only bring it to the edge.
    func testAMoveIntoATallMessageLandsInsideIt() {
        // Rows 90 to 105 laid out, 50 pt each, row 90 at −100; rows 79 and 120 are 3,000 pt.
        let laidOut = (90...105).map { Placed(id: "m\($0)", index: $0, top: CGFloat($0 - 92) * 50, bottom: CGFloat($0 - 91) * 50, dayHeader: nil) }
        func landing(_ delta: CGFloat) -> Policy.Landing? {
            Policy.landing(laidOut, by: delta, frameHeight: 600, rowCount: 200, lead: 12, tail: 12) { $0 == 79 || $0 == 120 ? 3000 : 50 }
        }
        // Row 79's top is 3,600 pt above the top edge and row 120's 1,400 pt below it.
        XCTAssertEqual(landing(3000), .row(index: 79, top: -600))
        XCTAssertEqual(landing(-3000), .row(index: 120, top: -1600))
        let tall = [Placed(id: "a", index: 0, top: 0, bottom: 50, dayHeader: nil), Placed(id: "b", index: 1, top: 50, bottom: 3050, dayHeader: nil)]
        XCTAssertNil(Policy.landing(tall, by: -1000, frameHeight: 600, rowCount: 10, lead: 12, tail: 12) { _ in 50 })
    }

    func testTheDayChipShowsTheDayAboveTheScreenAndIsPushedByTheNext() throws {
        let headers: [Int: String] = [0: "Monday", 40: "Tuesday"]
        func chip(_ rows: [Placed]) -> Policy.DayChip? {
            Policy.dayChip(rows: rows, dayHeader: { headers[$0] }, line: 8, headerTop: 12, chipHeight: 24)
        }
        XCTAssertNil(chip([Placed(id: "m0", index: 0, top: 0, bottom: 90, dayHeader: "Monday")]))
        XCTAssertEqual(chip([Placed(id: "m0", index: 0, top: -20, bottom: 70, dayHeader: "Monday")])?.text, "Monday")
        let resting = try XCTUnwrap(chip([Placed(id: "m30", index: 30, top: -10, bottom: 40, dayHeader: nil),
                                          Placed(id: "m31", index: 31, top: 40, bottom: 90, dayHeader: nil)]))
        XCTAssertEqual(resting, Policy.DayChip(text: "Monday", top: 8, opacity: 1))
        let pushed = try XCTUnwrap(chip([Placed(id: "m39", index: 39, top: -40, bottom: 20, dayHeader: nil),
                                         Placed(id: "m40", index: 40, top: 20, bottom: 110, dayHeader: "Tuesday")]))
        XCTAssertEqual(pushed.text, "Monday")
        XCTAssertEqual(pushed.top, 20 + 12 - 6 - 24)
        XCTAssertEqual(pushed.opacity, 1 - 6.0 / 24, accuracy: 0.001)
        XCTAssertEqual(chip([Placed(id: "m40", index: 40, top: 30, bottom: 120, dayHeader: "Tuesday")])?.text, "Monday")
    }
}

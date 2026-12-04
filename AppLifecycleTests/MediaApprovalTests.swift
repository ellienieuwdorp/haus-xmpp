import MessagingCore
import os
import XCTest
@testable import HausXMPP

@MainActor final class MediaApprovalTests: XCTestCase {
    private static func item(_ name: String, asset: String? = nil) -> MediaApprovalItem {
        var item = MediaApprovalItem(.prepared(PreparedAttachment(data: Data(), name: name, mediaType: "text/plain", width: nil, height: nil)))
        item.assetIdentifier = asset
        return item
    }

    // The picker reports every selected photo again, so what it knew keeps its edit and what is gone was taken out.
    func testPickingAgainReordersAndRemovesButKeepsEdits() {
        var edited = Self.item("a", asset: "A")
        edited.edit = .image(ImageEdit(quarterTurns: 1))
        let file = Self.item("file"), gone = Self.item("b", asset: "B"), new = Self.item("c", asset: "C")
        let merged = MediaFlowController.merged([edited, file, gone], with: [new, Self.item("again", asset: "A")], replacing: true)
        XCTAssertEqual(merged.map(\.id), [file.id, new.id, edited.id])
        XCTAssertEqual(merged.last?.edit, edited.edit)
    }

    func testAVideoTooLongIsSentAgainShortenedOnceAccepted() async throws {
        let video = Self.item("video")
        let (sends, sent) = AsyncStream.makeStream(of: MediaEdit?.self)
        let actions = MediaApprovalActions(send: { items, _ in
            sent.yield(items.first?.edit)
            return items.first?.edit == nil ? .tooLong(item: video.id, seconds: 30) : .done
        }, cancel: { _ in })
        let model = MediaApprovalModel(MediaApprovalRequest(items: [video], limit: 1), actions: actions)
        var edits = sends.makeAsyncIterator()
        model.send()
        let whole = await edits.next()
        XCTAssertEqual(whole, .some(nil))
        for _ in 0..<1000 where model.offer == nil { await Task.yield() }
        let offer = try XCTUnwrap(model.offer)
        XCTAssertFalse(model.sending, "the screen waits for an answer")
        model.answer(offer, accepted: true)
        let shortened = await edits.next()
        XCTAssertEqual(shortened, .some(.video(.first(30))))
        XCTAssertNil(model.offer)
    }

    func testRemovingTheItemOnScreenShowsItsNeighbourAndTheLastOneStays() {
        let items = ["a", "b", "c"].map { Self.item($0) }
        let model = MediaApprovalModel(MediaApprovalRequest(items: items, limit: 1, focus: items[1].id),
                                       actions: MediaApprovalActions(send: { _, _ in .done }, cancel: { _ in }))
        model.remove(items[1].id)
        XCTAssertEqual(model.focus, items[2].id)
        model.remove(items[2].id)
        XCTAssertEqual(model.focus, items[0].id)
        model.remove(items[0].id)
        XCTAssertEqual(model.items.map(\.id), [items[0].id])
    }

    // A view that makes a model each time it updates must not update again because of it, or it never comes to rest.
    func testMakingAModelObservesNothing() {
        var items = ["a", "b"].map { Self.item($0) }
        for index in items.indices { items[index].placeholder = UIImage() }
        let updated = OSAllocatedUnfairLock(initialState: false)
        let model = withObservationTracking {
            MediaApprovalModel(MediaApprovalRequest(items: items, limit: 1), actions: MediaApprovalActions(send: { _, _ in .done }, cancel: { _ in }))
        } onChange: { updated.withLock { $0 = true } }
        XCTAssertNil(model.page)
        model.remove(items[1].id)
        XCTAssertEqual(model.focus, items[0].id)
        XCTAssertFalse(updated.withLock { $0 })
    }

    func testATouchTakesTheNearestHandleOrThePlayhead() {
        let strip = TrimStripGeometry(width: 332, duration: 30), trim = VideoTrim(start: 10, end: 20)
        XCTAssertEqual(strip.x(10), 116)
        XCTAssertEqual(strip.seconds(116), 10)
        XCTAssertEqual(strip.end(at: 100, trim: trim, reach: 14), .start)
        XCTAssertEqual(strip.end(at: 228, trim: trim, reach: 14), .end)
        XCTAssertNil(strip.end(at: 166, trim: trim, reach: 14))
        XCTAssertNil(strip.end(at: 20, trim: trim, reach: 14))
        let short = VideoTrim(start: 10, end: 10.5)
        XCTAssertEqual(strip.end(at: 118, trim: short, reach: 14), .start, "handles that close still share the touches between them")
        XCTAssertEqual(strip.end(at: 120, trim: short, reach: 14), .end)
    }

    // Moves that come while a frame is being found leave only the newest one to find.
    func testOnlyTheNewestSeekWaits() {
        var queue = SeekQueue()
        let seeks = (0..<4).map { SeekQueue.Seek(seconds: Double($0), exact: $0 == 3) }
        XCTAssertEqual(queue.request(seeks[0]), seeks[0])
        XCTAssertNil(queue.request(seeks[1]))
        XCTAssertNil(queue.request(seeks[2]))
        XCTAssertNil(queue.request(seeks[3]))
        XCTAssertEqual(queue.finished(), seeks[3])
        XCTAssertNil(queue.finished())
        XCTAssertEqual(queue.request(seeks[0]), seeks[0])
    }
}

import MessageStore
import UIKit
import XCTest
@testable import HausXMPP

@MainActor
final class CoalescedReloadTests: XCTestCase {
    // Parks until released, so requests can be made "during" a load.
    @MainActor private final class Gate {
        var scopes: [CoalescedReload.Scope] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func load(_ scope: CoalescedReload.Scope) async {
            scopes.append(scope)
            await withCheckedContinuation { waiting.append($0) }
        }
        func release() { waiting.removeFirst().resume() }
        func started(_ count: Int) async { while scopes.count < count { await Task.yield() } }
    }

    func testBurstDuringLoadCostsTwoLoadsAndUnionsScopes() async {
        let gate = Gate()
        let reload = CoalescedReload { await gate.load($0) }
        let first = Task { await reload.request(.chats) }
        await gate.started(1)
        var requested = 0
        var finished = 0
        let burst = (0..<200).map { index in
            Task {
                requested += 1
                await reload.request(index.isMultiple(of: 2) ? .chats : .openChat)
                finished += 1
            }
        }
        while requested < burst.count { await Task.yield() }
        gate.release()
        // The first caller is done after its own load, not after the follow-up the burst caused.
        await first.value
        await gate.started(2)
        // The load these callers joined predates their request, so none may have returned yet.
        XCTAssertEqual(finished, 0)
        gate.release()
        for task in burst { await task.value }
        XCTAssertEqual(finished, 200)
        XCTAssertEqual(gate.scopes, [.chats, .all])
    }
}

// Offsets are decided inside `update`, so no frame can show a window at the wrong position.
@MainActor
final class TimelineOffsetTests: XCTestCase {
    private var window: UIWindow!
    private var controller: ConversationTimelineController!

    override func setUp() async throws {
        controller = ConversationTimelineController()
        window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
        controller = nil
    }

    private var collectionView: UICollectionView { controller.view.subviews.compactMap { $0 as? UICollectionView }.first! }
    private var bottomOffset: CGFloat {
        max(-collectionView.adjustedContentInset.top, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
    }

    private func messages(_ range: ClosedRange<Int>) -> [TimelineMessage] {
        range.map { TimelineMessage(id: "m\($0)", body: "Message \($0)" + ($0.isMultiple(of: 7) ? ", long enough to wrap onto a second line of the bubble." : ""),
                                    isOutgoing: $0.isMultiple(of: 3), isStarred: false) }
    }

    private func identifier(at path: IndexPath) -> String? {
        (collectionView.dataSource as? UICollectionViewDiffableDataSource<Int, String>)?.itemIdentifier(for: path)
    }

    func testFirstContentIsAtTheNewestMessageWhenUpdateReturns() {
        controller.update(messages: messages(151...250), onToggleStar: { _ in })
        XCTAssertEqual(collectionView.numberOfItems(inSection: 0), 100)
        XCTAssertEqual(collectionView.contentOffset.y, bottomOffset, accuracy: 0.5)
        let visible = collectionView.indexPathsForVisibleItems.compactMap(identifier)
        XCTAssertTrue(visible.contains("m250"))
        XCTAssertFalse(visible.contains("m151"))
    }

    func testAnArrivingMessageAtTheTailIsFollowedWhenUpdateReturns() {
        controller.update(messages: messages(151...250), onToggleStar: { _ in })
        controller.update(messages: messages(152...251), onToggleStar: { _ in })
        // Off-window: no slide, so the offset is final at once.
        XCTAssertEqual(collectionView.contentOffset.y, bottomOffset, accuracy: 0.5)
    }
}

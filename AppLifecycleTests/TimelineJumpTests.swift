import UIKit
import XCTest
@testable import HausXMPP

@MainActor
final class TimelineJumpTests: XCTestCase {
    private final class History: TimelineHistory {
        let accountID = "me@example.org"
        let messagesLoadedFor: String? = "alex@example.org"
        let oldestLoadedMessageID: String? = "m1"
        let openUnread = OpenChatUnread()
        let openChatRevision = 0
        func hasLoaded(_ messageID: String) -> Bool { true }
        func showMessages(around messageID: String) { XCTFail("the message is there") }
        func requestEarlierHistory() -> Bool { false }
        func isBackfilling(chat: String) -> Bool { false }
        func quotedMessageID(_ reference: String, in chatID: String) -> String? { reference }
        func timelineFollowsNewest(_ follows: Bool) {}
        func messageIsMissing() { XCTFail("the message is there") }
    }

    // A tap on a result brings the whole chat back around the message. The unread messages above it stay unread until the
    // reader goes to the newest one.
    func testATapOnAResultShowsItInTheChatAndReadsNothingItPassed() async throws {
        let history = History(), controller = ConversationTimelineController()
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        await waitForAppearance(of: controller)
        var displayed: [String] = []
        func show(_ ids: [Int], results: Bool) {
            controller.unread = results ? nil : history.openUnread
            let messages = ids.map { index in
                var message = TimelineMessage(id: "m\(index)", body: "Message \(index)", isOutgoing: false, isStarred: false)
                message.isResult = results
                return message
            }
            controller.update(messages: messages, onToggleStar: { _ in }, onDisplayed: { if !results { displayed.append($0) } })
        }
        controller.setChat("alex@example.org", history: history, onShowQuote: { show(Array(1...100), results: false) })
        show(Array(40...60), results: true)
        let list = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        list.layoutIfNeeded()
        func frame(_ item: Int) throws -> CGRect { try XCTUnwrap(list.layoutAttributesForItem(at: IndexPath(item: item, section: 0))).frame }
        // On screen where the slide starts, above it where the slide ends.
        let rowsAbove = Int(list.bounds.height / 2 / (try frame(20).minY - frame(19).minY)) + 2
        history.openUnread.opened(firstUnread: "m\(60 - rowsAbove)", count: 41 + rowsAbove)
        let hit = IndexPath(item: 20, section: 0)
        XCTAssertEqual(list.delegate?.collectionView?(list, shouldSelectItemAt: hit), true)
        list.delegate?.collectionView?(list, didSelectItemAt: hit)

        let landed = expectation(description: "the slide to the message ended")
        func look() {
            if controller.jump.highlightedID == "m60", controller.jump.scrollTarget == nil { return landed.fulfill() }
            if !window.isHidden { DispatchQueue.main.async(execute: look) }
        }
        look()
        await fulfillment(of: [landed], timeout: 30)
        XCTAssertTrue(list.bounds.contains(try frame(59)))
        XCTAssertLessThanOrEqual(try frame(59 - rowsAbove).maxY, list.bounds.minY, "the first unread message is above the screen")
        XCTAssertEqual(list.delegate?.collectionView?(list, shouldSelectItemAt: hit), false, "a message in the chat is not a result")
        XCTAssertEqual(displayed, [])
        controller.jumpToNewest()
        controller.jumpToNewest()
        XCTAssertEqual(displayed.last, "m100")
    }
}

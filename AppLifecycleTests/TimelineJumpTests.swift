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
        func hasLoaded(_ messageID: String) -> Bool { true }
        func loadOlderMessages(all: Bool) -> Bool { false }
        func isBackfilling(chat: String) -> Bool { false }
        func quotedMessageID(_ reference: String, in chatID: String) -> String? { reference }
        func couldNotShowMessage(stored: Bool) { XCTFail("the message is there") }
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
        controller.viewDidAppear(false)
        history.openUnread.opened(firstUnread: "m5", count: 96)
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
        show([60, 70], results: true)
        let list = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        list.layoutIfNeeded()
        let hit = IndexPath(item: 0, section: 0)
        XCTAssertEqual(list.delegate?.collectionView?(list, shouldSelectItemAt: hit), true)
        list.delegate?.collectionView?(list, didSelectItemAt: hit)

        let landed = expectation(description: "the message is in view and lit")
        func look() {
            let lit = list.visibleCells.contains { cell in
                list.bounds.contains(cell.frame) && cell.contentView.subviews.contains { $0 is TimelineHighlightView && $0.alpha == 1 }
            }
            guard !lit || list.numberOfItems(inSection: 0) != 100 else { return landed.fulfill() }
            if !window.isHidden { DispatchQueue.main.async(execute: look) }
        }
        look()
        await fulfillment(of: [landed], timeout: 30)
        XCTAssertEqual(list.delegate?.collectionView?(list, shouldSelectItemAt: hit), false, "a message in the chat is not a result")
        XCTAssertEqual(displayed, [])
        controller.jumpToNewest()
        controller.jumpToNewest()
        XCTAssertEqual(displayed.last, "m100")
    }
}

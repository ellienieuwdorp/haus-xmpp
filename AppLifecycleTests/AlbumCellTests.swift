import UIKit
import XCTest
@testable import HausXMPP

// An album's tiles are messages of their own: VoiceOver reaches each, and its actions act on that one.
@MainActor
final class AlbumCellTests: XCTestCase {
    private let controller = ConversationTimelineController()
    private var window: UIWindow?

    override func setUp() async throws {
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        self.window = window
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    private func photo(_ index: Int, outgoing: Bool) -> TimelineMessage {
        TimelineMessage(id: "p\(index)", body: "", isOutgoing: outgoing, isStarred: false,
                        attachment: TimelineAttachment(name: "p.jpg", mediaType: "image/jpeg", size: 1_000, width: 1200, height: 900),
                        sentAt: Date(timeIntervalSince1970: 1_789_380_000 + Double(index)), status: outgoing ? .serverAccepted : nil,
                        reactions: index == 1 ? [TimelineReaction(emoji: "❤️", count: 1, isSelected: false)] : [], canReact: true)
    }

    private func descendants(of view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }

    func testEachTileSpeaksAndActsForItsOwnMessage() throws {
        let collection = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let source = try XCTUnwrap(collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>)
        controller.unread = OpenChatUnread()
        for outgoing in [true, false] {
            var replies: [String] = [], displayed: [String] = []
            controller.onAttachmentDisplayed = { displayed.append($0) }
            func show(_ count: Int) {
                controller.update(messages: (0..<count).map { photo($0, outgoing: outgoing) }, onToggleStar: { _ in }, onReply: { replies.append($0) })
                collection.layoutIfNeeded()
            }
            show(2)
            // The third joins the album while it is on screen, and is downloaded as any photo in sight.
            displayed = []
            show(3)
            XCTAssertTrue(displayed.contains("p2"))
            XCTAssertEqual(collection.numberOfItems(inSection: 0), 1)
            let path = try XCTUnwrap(source.indexPath(for: "p2"), "a message is found inside its album")
            let speakers = descendants(of: try XCTUnwrap(collection.cellForItem(at: path)).contentView)
                .filter { $0.isAccessibilityElement && !$0.isHidden && !($0.accessibilityCustomActions ?? []).isEmpty }
            XCTAssertEqual(speakers.count, 3)
            for speaker in speakers {
                let reply = try XCTUnwrap(speaker.accessibilityCustomActions?.first { $0.name == "Reply" })
                _ = reply.actionHandler?(reply)
            }
            XCTAssertEqual(replies.sorted(), ["p0", "p1", "p2"])
            let frames = speakers.map { $0.convert($0.bounds, to: collection) }
            XCTAssertEqual(frames.map(\.maxX).max() ?? 0, outgoing ? collection.bounds.width - 16 : 296, accuracy: 0.5, "on its sender's side")
            XCTAssertEqual(frames.map(\.minX).min() ?? 0, outgoing ? collection.bounds.width - 296 : 16, accuracy: 0.5, "on its sender's side")
        }
    }
}

import MessageStore
import UIKit
import UIKit.UIGestureRecognizerSubclass
import XCTest
@testable import HausXMPP

// A long press in the timeline, up to the menu it opens. Animations are off, so every view is where it ends up.
@MainActor
final class MessageMenuTests: XCTestCase {
    private let controller = ConversationTimelineController()
    private var window: UIWindow?
    private let sentAt = Date(timeIntervalSince1970: 1_789_380_000)

    override func setUp() async throws {
        UIView.setAnimationsEnabled(false)
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        self.window = window
    }

    // Only one menu can be open in the app.
    override func tearDown() async throws {
        if let menu { try await close(menu) }
        try await super.tearDown()
        UIView.setAnimationsEnabled(true)
        window?.isHidden = true
        window = nil
    }

    func testAMessageTallerThanTheWindowKeepsItsMenuOnScreen() async throws {
        let long = (1...200).map { "Line \($0)" }.joined(separator: "\n")
        for outgoing in [true, false] {
            let menu = try await openMenu(on: TimelineMessage(id: outgoing ? "sent" : "received", body: long, isOutgoing: outgoing, isStarred: false,
                                                              sentAt: sentAt, canEdit: outgoing, canUnsend: outgoing, canReport: !outgoing))
            let frame = onScreen(menu)
            XCTAssertTrue(safeArea.contains(frame), "\(frame) in \(safeArea)")
            XCTAssertEqual(frame.height, menu.contentHeight, "no need to scroll")
            let strip = onScreen(try XCTUnwrap(strip))
            XCTAssertTrue(safeArea.contains(strip), "\(strip) in \(safeArea)")
            XCTAssertGreaterThan(frame.minY - strip.maxY, 100, "the message shows between them")
            try await close(menu)
        }
    }

    func testTheLargestTextSizeWrapsTitlesAndScrollsTheMenu() async throws {
        window?.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        let menu = try await openMenu(on: TimelineMessage(id: "own", body: "Ten it is", isOutgoing: true, isStarred: false, sentAt: sentAt, status: .failed,
                                                          canEdit: true, canUnsend: true))
        let frame = onScreen(menu)
        XCTAssertTrue(safeArea.contains(frame), "\(frame) in \(safeArea)")
        XCTAssertLessThan(frame.height, menu.contentHeight)
        XCTAssertTrue(menu.scroller.isScrollEnabled)
        for title in descendants(of: menu).compactMap({ $0 as? UILabel }) {
            let needed = title.sizeThatFits(CGSize(width: title.bounds.width, height: .greatestFiniteMagnitude))
            XCTAssertGreaterThan(title.bounds.width, 0)
            XCTAssertLessThanOrEqual(needed.height, title.bounds.height, title.text ?? "")
        }
    }

    func testAPlaceholderOffersNoReactions() async throws {
        for message in [TimelineMessage(id: "unreadable", body: "", isOutgoing: false, isStarred: false, sentAt: sentAt, unreadable: .decryptFailed),
                        TimelineMessage(id: "unsent", body: "", isOutgoing: true, isStarred: false, sentAt: sentAt, isRetracted: true)] {
            let menu = try await openMenu(on: message)
            XCTAssertNil(strip, message.id)
            try await close(menu)
        }
    }

    private var safeArea: CGRect { window.map { $0.bounds.inset(by: $0.safeAreaInsets) } ?? .zero }
    private func onScreen(_ view: UIView) -> CGRect { view.convert(view.bounds, to: window) }
    private func descendants(of view: UIView?) -> [UIView] { (view?.subviews ?? []).flatMap { [$0] + descendants(of: $0) } }

    // Holds the message until its menu is up.
    private func openMenu(on message: TimelineMessage) async throws -> MessageActionMenuView {
        controller.update(messages: [message], typing: nil, onToggleStar: { _ in }, onOpenEncryption: {})
        let collectionView = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        collectionView.layoutIfNeeded()
        let dataSource = try XCTUnwrap(collectionView.dataSource as? UICollectionViewDiffableDataSource<Int, String>)
        let cell = try XCTUnwrap(collectionView.cellForItem(at: XCTUnwrap(dataSource.indexPath(for: message.id))), "\(message.id) is on screen")
        let press = try XCTUnwrap(descendants(of: cell.contentView).flatMap { $0.gestureRecognizers ?? [] }
            .first { type(of: $0) == UILongPressGestureRecognizer.self && $0.delegate === cell })
        // UIKit can picture a view only once it was drawn, and a recognizer begins again only once it was reset.
        let ready = expectation(description: "\(message.id) can be pressed")
        look(for: ready) { press.state == .possible && press.view?.snapshotView(afterScreenUpdates: false) != nil }
        await fulfillment(of: [ready], timeout: 30)
        press.state = .began
        let opened = expectation(description: "the menu of \(message.id) opens")
        look(for: opened) { self.menu != nil }
        await fulfillment(of: [opened], timeout: 30)
        press.state = .ended
        window?.layoutIfNeeded()
        return try XCTUnwrap(menu)
    }

    private func close(_ menu: MessageActionMenuView) async throws {
        try XCTUnwrap(descendants(of: menu).compactMap { $0 as? UIControl }.first).sendActions(for: .touchUpInside)
        let closed = expectation(description: "the menu closes")
        look(for: closed) { self.menu == nil }
        await fulfillment(of: [closed], timeout: 30)
    }

    private var strip: ReactionStrip? { descendants(of: window).compactMap { $0 as? ReactionStrip }.first }
    private var menu: MessageActionMenuView? { descendants(of: window).compactMap { $0 as? MessageActionMenuView }.first }

    private func look(for seen: XCTestExpectation, _ holds: @escaping @MainActor () -> Bool) {
        guard window != nil else { return }
        if holds() { seen.fulfill() } else { DispatchQueue.main.async { self.look(for: seen, holds) } }
    }
}

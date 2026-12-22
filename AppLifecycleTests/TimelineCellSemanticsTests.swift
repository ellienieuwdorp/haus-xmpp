import MessageStore
import SafariServices
import UIKit
import UIKit.UIGestureRecognizerSubclass
import XCTest
@testable import HausXMPP

// The long-press menu and the VoiceOver custom actions read the same action list, so the custom actions stand for
// the menu here.
@MainActor
final class TimelineCellSemanticsTests: XCTestCase {
    private var window: UIWindow!
    private var controller: ConversationTimelineController!
    private let sentAt = Date(timeIntervalSince1970: 1_789_380_000)

    override func setUp() async throws {
        controller = ConversationTimelineController()
        window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        await waitForAppearance(of: controller)
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
        controller = nil
    }

    private var collectionView: UICollectionView { controller.view.subviews.compactMap { $0 as? UICollectionView }.first! }
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>? { collectionView.dataSource as? UICollectionViewDiffableDataSource<Int, String> }

    private func show(_ messages: [TimelineMessage], typing: TimelineTyping? = nil, onOpenEncryption: @escaping () -> Void = {}) {
        controller.update(messages: messages, typing: typing, onToggleStar: { _ in }, onOpenEncryption: onOpenEncryption)
        collectionView.layoutIfNeeded()
    }

    private func descendants(of view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }

    private func cell(at path: IndexPath) throws -> UICollectionViewCell {
        try XCTUnwrap(collectionView.cellForItem(at: path), "item \(path.item) is on screen")
    }

    // The visible view carrying the message's actions: its text, or the file when there is no caption.
    private func speaker(_ id: String) throws -> UIView {
        let path = try XCTUnwrap(dataSource?.indexPath(for: id), id)
        let speakers = descendants(of: try cell(at: path).contentView)
            .filter { $0.isAccessibilityElement && !$0.isHidden && !($0.accessibilityCustomActions ?? []).isEmpty }
        XCTAssertEqual(speakers.count, 1, "\(id) has one element speaking for it")
        return try XCTUnwrap(speakers.first, "\(id) can be reached by VoiceOver")
    }

    private func bubble(_ id: String) throws -> CGRect {
        let bubble = try XCTUnwrap(try speaker(id).superview)
        return bubble.convert(bubble.bounds, to: collectionView)
    }

    private func actions(_ view: UIView) -> [String] { view.accessibilityCustomActions?.map(\.name) ?? [] }

    func testUnreadablePlaceholdersAreNoticesOnTheirSendersSide() throws {
        var opened = 0
        show([
            TimelineMessage(id: "own", body: "", isOutgoing: true, isStarred: false, sentAt: sentAt, status: .serverAccepted, unreadable: .notForThisDevice),
            TimelineMessage(id: "incoming", body: "", isOutgoing: false, isStarred: false, sentAt: sentAt, unreadable: .decryptFailed),
        ], onOpenEncryption: { opened += 1 })
        let own = try speaker("own")
        let incoming = try speaker("incoming")
        XCTAssertEqual((own as? UITextView)?.text, "Sent from another device and not encrypted for this iPhone")
        XCTAssertEqual((incoming as? UITextView)?.text, "Couldn't read this message")
        // VoiceOver hears who it is from and why there is no text; a sender without a name is "Contact".
        XCTAssertTrue(own.accessibilityLabel?.hasPrefix("You: Sent from another device and not encrypted for this iPhone, not readable on this device") == true,
                      own.accessibilityLabel ?? "no label")
        XCTAssertTrue(incoming.accessibilityLabel?.hasPrefix("Contact: Couldn't read this message, not readable on this device") == true,
                      incoming.accessibilityLabel ?? "no label")
        // A notice, never content: nothing to reply to, copy, star or select; only why it is unreadable.
        XCTAssertEqual(actions(own), ["Encryption details"])
        XCTAssertEqual(actions(incoming), ["Encryption details"])
        let details = try XCTUnwrap(incoming.accessibilityCustomActions?.first)
        XCTAssertEqual(details.actionHandler?(details), true)
        XCTAssertEqual(opened, 1, "Encryption details opens the chat's encryption screen")
        // The own-device send on the trailing side, the incoming one on the leading side.
        XCTAssertEqual(try bubble("own").maxX, collectionView.bounds.width - 16, accuracy: 0.5)
        XCTAssertEqual(try bubble("incoming").minX, 16, accuracy: 0.5)
    }

    func testAnUnsentOwnMessageKeepsAQuietBubbleThatCanOnlyBeStarred() throws {
        show([TimelineMessage(id: "m", body: "That sounds perfect. Around ten?", isOutgoing: true, isStarred: false, sentAt: sentAt,
                              status: .serverAccepted, canEdit: true, canUnsend: true)])
        let original = try bubble("m").width
        show([TimelineMessage(id: "m", body: "", isOutgoing: true, isStarred: false, sentAt: sentAt, status: .serverAccepted, isRetracted: true)])
        let placeholder = try speaker("m")
        XCTAssertEqual((placeholder as? UITextView)?.text, "You unsent a message")
        XCTAssertTrue(placeholder.accessibilityLabel?.hasPrefix("You: You unsent a message") == true, placeholder.accessibilityLabel ?? "no label")
        XCTAssertEqual(actions(placeholder), ["Star message"])
        // Its bubble stays on the trailing side and never outgrows the message it replaced.
        let unsent = try bubble("m")
        XCTAssertLessThanOrEqual(unsent.width, max(original, 240) + 0.5)
        XCTAssertEqual(unsent.maxX, collectionView.bounds.width - 16, accuracy: 0.5)
    }

    // Which menu actions is `MessageActionMenuTests`' concern.
    func testVoiceOverOffersTheMenuThenTheFileThenReactions() throws {
        var reacted: [String] = []
        controller.update(messages: [TimelineMessage(id: "own", body: "See you there", isOutgoing: true, isStarred: false,
                                                     attachment: TimelineAttachment(name: "plan.pdf", mediaType: "application/pdf", size: 2_000, width: nil, height: nil,
                                                                                    download: .failed),
                                                     sentAt: sentAt, status: .serverAccepted, canReact: true, isEdited: true, canEdit: true, canUnsend: true)],
                          onToggleStar: { _ in }, onReaction: { reacted.append("\($0) \($1)") })
        collectionView.layoutIfNeeded()
        let own = try speaker("own")
        XCTAssertEqual(actions(own), ["Reply", "Copy", "Star message", "Select text", "Edit", "Unsend", "Download file",
                                      "Add heart reaction", "Add thumbs up reaction", "Add tears of joy reaction",
                                      "Add surprised reaction", "Add sad reaction", "Add folded hands reaction"])
        let thumbsUp = try XCTUnwrap(own.accessibilityCustomActions?.first { $0.name == "Add thumbs up reaction" })
        XCTAssertEqual(thumbsUp.actionHandler?(thumbsUp), true)
        XCTAssertEqual(reacted, ["own 👍"])
        XCTAssertTrue(own.accessibilityLabel?.hasPrefix("You: See you there, edited, File plan.pdf, could not be downloaded") == true, own.accessibilityLabel ?? "no label")
    }

    // Every message reserves the star's slot.
    func testStarringKeepsTheBubbleWhereItWas() throws {
        for isOutgoing in [true, false] {
            let message = { (starred: Bool) in
                TimelineMessage(id: "m", body: "Ok", isOutgoing: isOutgoing, isStarred: starred, sentAt: self.sentAt,
                                status: isOutgoing ? .serverAccepted : nil)
            }
            show([message(false)])
            let before = try bubble("m")
            show([message(true)])
            XCTAssertEqual(try bubble("m"), before, isOutgoing ? "own" : "received")
            show([message(false)])
            XCTAssertEqual(try bubble("m"), before, isOutgoing ? "own" : "received")
        }
    }

    // TextKit adds the font's leading below the last line, so it comes out of the text's bottom inset and then the gap
    // to the footer, in every script.
    func testTheFooterFollowsTheLastLineLessTheFontsLeading() throws {
        let bodies = [("latin", "Ok, see you there"), ("korean", "알겠어요, 거기서 봐요"), ("japanese", "了解、そこで会いましょう")]
        show(bodies.map { TimelineMessage(id: $0.0, body: $0.1, isOutgoing: false, isStarred: false, sentAt: sentAt) })
        for (id, _) in bodies {
            let text = try XCTUnwrap(try speaker(id) as? UITextView, id)
            let footer = try XCTUnwrap(text.superview?.subviews.first { $0 is UIStackView }, "\(id) has a footer")
            let leading = max(0, text.font?.leading ?? 0)
            XCTAssertEqual(text.textContainerInset.bottom, max(0, 3 - leading), accuracy: 0.01, id)
            XCTAssertEqual(footer.frame.minY - text.frame.maxY, min(0, 3 - leading), accuracy: 0.5, id)
        }
    }

    // A peer may send a dozen distinct reactions to a short message: the ones that do not fit fold into one "+N" pill
    // that accounts for every reaction.
    func testManyReactionsStayOnScreenAndNeverWidenTheBubble() throws {
        let emoji = ["❤️", "👍", "😂", "😮", "😢", "🙏", "🎉", "🔥", "👀", "💯", "✨", "🤔"]
        let reactions = emoji.enumerated().map { TimelineReaction(emoji: $1, count: $0 < 3 ? 12 : 1, isSelected: false) }
        for isOutgoing in [true, false] {
            let message = { (reactions: [TimelineReaction]) in
                TimelineMessage(id: "m", body: "OK", isOutgoing: isOutgoing, isStarred: false, sentAt: self.sentAt,
                                status: isOutgoing ? .serverAccepted : nil, reactions: reactions)
            }
            show([message([])])
            let bare = try bubble("m")
            show([message(reactions)])
            XCTAssertEqual(try bubble("m").width, bare.width, isOutgoing ? "own" : "received")
            let content = try cell(at: IndexPath(item: 0, section: 0)).contentView
            func shown(_ view: UIView) -> Bool { view === content || (!view.isHidden && view.superview.map(shown) == true) }
            let labels = descendants(of: content).compactMap { $0 as? UILabel }.filter { shown($0) && $0.text != nil }
            let pills = labels.filter { emoji.contains($0.text!) }
            let overflow = try XCTUnwrap(labels.first { $0.text!.hasPrefix("+") }, "an overflow pill")
            XCTAssertEqual(pills.count + (Int(overflow.text!.dropFirst()) ?? 0), emoji.count)
            for label in pills + [overflow] {
                let frame = label.convert(label.bounds, to: collectionView)
                XCTAssertGreaterThanOrEqual(frame.minX, 16, "\(label.text!) \(isOutgoing ? "own" : "received")")
                XCTAssertLessThanOrEqual(frame.maxX, collectionView.bounds.width - 16, "\(label.text!) \(isOutgoing ? "own" : "received")")
            }
        }
    }

    // A photo without a caption hides its text view, so the photo itself speaks for the message.
    func testACaptionlessPhotoSpeaksForItselfAndItsQuote() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        show([TimelineMessage(id: "photo", body: "", isOutgoing: true, isStarred: false,
                              attachment: TimelineAttachment(name: "IMG_0001.jpg", mediaType: "image/jpeg", size: 120_000, width: 1200, height: 900, localURL: file),
                              sentAt: sentAt, status: .serverAccepted, reply: TimelineReply(author: "You", body: "Love this view"))])
        let photo = try speaker("photo")
        XCTAssertFalse(photo is UITextView, "the file, not the hidden text view, speaks")
        let label = try XCTUnwrap(photo.accessibilityLabel)
        XCTAssertTrue(label.hasPrefix("You, Photo IMG_0001.jpg"), label)
        XCTAssertTrue(label.contains("Replying to You: Love this view"), label)
        XCTAssertTrue(photo.accessibilityTraits.contains(.image))
        XCTAssertEqual(actions(photo).prefix(1), ["Reply"])
        XCTAssertTrue(actions(photo).contains("Open photo"))
    }

    // The card adds its phrase to the label, every link gets an action after the menu's, the Links rotor walks them,
    // and the card takes the media width rule above the text.
    func testLinksAndTheCardSpeakThroughTheBubblesOneElement() throws {
        var chats: [String] = []
        controller.onOpenChat = { chats.append($0) }
        let card = TimelineLinkPreview(url: URL(string: "https://example.org/a")!, host: "example.org", title: "Council approves the bridge",
                                       summary: "Construction starts in spring.", variant: .text)
        show([TimelineMessage(id: "card", body: "See example.org/a", isOutgoing: false, isStarred: false, linkPreview: card, sentAt: sentAt),
              TimelineMessage(id: "links", body: "Ring +31 6 12345678 or write xmpp:romeo@montague.lit", isOutgoing: true, isStarred: false,
                              sentAt: sentAt, status: .serverAccepted)])

        let carded = try speaker("card")
        XCTAssertEqual(carded.accessibilityLabel?.hasPrefix("Contact: See example.org/a, Link preview: Council approves the bridge, example.org"), true,
                       carded.accessibilityLabel ?? "no label")
        XCTAssertEqual(actions(carded), ["Reply", "Copy", "Star message", "Select text", "Open link example.org/a"])
        let bubble = try XCTUnwrap(carded.superview)
        let cardView = try XCTUnwrap(descendants(of: bubble).first { $0 is LinkPreviewCardView })
        XCTAssertTrue(cardView.accessibilityElementsHidden, "the card's labels are read in the bubble's label, not on their own")
        XCTAssertEqual(bubble.bounds.width, 280, accuracy: 0.5, "a short message with a card takes the media width")
        XCTAssertEqual(cardView.convert(cardView.bounds, to: bubble).width, 280 - 16, accuracy: 0.5)
        XCTAssertLessThanOrEqual(cardView.convert(cardView.bounds, to: bubble).maxY, carded.frame.minY + 0.5, "the card sits above the text")

        let linked = try speaker("links")
        XCTAssertEqual(actions(linked).suffix(2), ["Call +31 6 12345678", "Open chat xmpp:romeo@montague.lit"])
        let rotor = try XCTUnwrap(linked.accessibilityCustomRotors?.first)
        XCTAssertEqual(rotor.systemRotorType, .link)
        let textView = try XCTUnwrap(linked as? UITextView)
        var walked: [String] = []
        let search = UIAccessibilityCustomRotorSearchPredicate()
        search.searchDirection = .next
        search.currentItem = UIAccessibilityCustomRotorItemResult(targetElement: linked, targetRange: nil)
        while let item = rotor.itemSearchBlock(search), let range = item.targetRange {
            walked.append(textView.text(in: range) ?? "")
            search.currentItem = item
        }
        XCTAssertEqual(walked, ["+31 6 12345678", "xmpp:romeo@montague.lit"])
        search.searchDirection = .previous
        XCTAssertEqual(rotor.itemSearchBlock(search)?.targetRange.flatMap(textView.text(in:)), "+31 6 12345678")

        let chat = try XCTUnwrap(linked.accessibilityCustomActions?.last)
        XCTAssertEqual(chat.actionHandler?(chat), true)
        XCTAssertEqual(chats, ["romeo@montague.lit"])
        // Web links open in the in-app browser unless "Open links in Safari" is on (off by default).
        XCTAssertFalse(LinkSettings.shared.openInSafari)
        let open = try XCTUnwrap(carded.accessibilityCustomActions?.last)
        XCTAssertEqual(open.actionHandler?(open), true)
        let browser = try XCTUnwrap(controller.presentedViewController as? SFSafariViewController)
        browser.dismiss(animated: false)
    }

    // The text view takes no touches, so the bubble hit-tests links itself; a long press on a link still opens the menu.
    // The recognizers are the cell's own; only where the finger lands is chosen here.
    func testATapOnADrawnLinkOrTheCardOpensItAndPlainTextIsLeftAlone() async throws {
        var chats: [String] = []
        let opened = expectation(description: "the link opens its chat")
        controller.onOpenChat = { chats.append($0); opened.fulfill() }
        let card = TimelineLinkPreview(url: URL(string: "https://example.org/a")!, host: "example.org", title: "Council approves the bridge",
                                       summary: nil, variant: .text)
        show([TimelineMessage(id: "link", body: "xmpp:romeo@montague.lit\nsee you at ten", isOutgoing: false, isStarred: false, sentAt: sentAt),
              TimelineMessage(id: "card", body: "See example.org/a", isOutgoing: false, isStarred: false, linkPreview: card, sentAt: sentAt)])

        let textView = try XCTUnwrap(try speaker("link") as? UITextView)
        let bubble = try XCTUnwrap(textView.superview)
        let cell = try self.cell(at: XCTUnwrap(dataSource?.indexPath(for: "link")))
        let tap = try recognizer(UITapGestureRecognizer.self, on: bubble, of: cell, pinnedAs: PinnedTap.self)
        let press = try recognizer(UILongPressGestureRecognizer.self, on: bubble, of: cell, pinnedAs: PinnedPress.self)
        // The first line is the link, the second plain text; points sit inside each line's text.
        let lineHeight = try XCTUnwrap(textView.font).lineHeight
        let onLink = CGPoint(x: textView.textContainerInset.left + 30, y: textView.textContainerInset.top + lineHeight / 2)
        let onPlain = CGPoint(x: onLink.x, y: onLink.y + lineHeight)

        PinnedTouch.at = (onPlain, textView)
        XCTAssertFalse(cell.gestureRecognizerShouldBegin(tap), "plain text: the tap is not the link's")
        PinnedTouch.at = (onLink, textView)
        XCTAssertTrue(cell.gestureRecognizerShouldBegin(tap))
        XCTAssertTrue(cell.gestureRecognizerShouldBegin(press), "a long press on a link still opens the menu")
        // UIKit calls a recognizer's actions in a later turn of the run loop.
        tap.state = .ended
        await fulfillment(of: [opened], timeout: 30)
        XCTAssertEqual(chats, ["romeo@montague.lit"])

        let cardBubble = try XCTUnwrap(try speaker("card").superview)
        let cardView = try XCTUnwrap(descendants(of: cardBubble).first { $0 is LinkPreviewCardView })
        let cardCell = try self.cell(at: XCTUnwrap(dataSource?.indexPath(for: "card")))
        let cardTap = try recognizer(UITapGestureRecognizer.self, on: cardBubble, of: cardCell, pinnedAs: PinnedTap.self)
        PinnedTouch.at = (CGPoint(x: cardView.bounds.midX, y: cardView.bounds.midY), cardView)
        XCTAssertTrue(cardCell.gestureRecognizerShouldBegin(cardTap))
        let browser = sight("the card opens its link") { self.controller.presentedViewController is SFSafariViewController }
        cardTap.state = .ended
        await fulfillment(of: [browser], timeout: 30)
        controller.dismiss(animated: false)
        PinnedTouch.at = nil
    }

    // An image too small or too tall for the large layout gets a 56 pt thumbnail beside the text.
    func testASmallImageCardKeepsItsThumbnailBesideTheText() throws {
        let square = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 120, height: 120)) }
        let card = TimelineLinkPreview(url: URL(string: "https://example.org/a")!, host: "example.org", title: "Bridge", summary: nil,
                                       image: .data(square), variant: .small, imageAspectRatio: 1)
        show([TimelineMessage(id: "card", body: "See example.org/a", isOutgoing: true, isStarred: false, linkPreview: card, sentAt: sentAt,
                              status: .serverAccepted)])
        let cardView = try XCTUnwrap(descendants(of: try XCTUnwrap(try speaker("card").superview)).first { $0 is LinkPreviewCardView })
        let thumbnail = try XCTUnwrap(descendants(of: cardView).first { $0 is UIImageView && !$0.isHidden })
        let title = try XCTUnwrap(descendants(of: cardView).first { ($0 as? UILabel)?.text == "Bridge" })
        XCTAssertGreaterThanOrEqual(cardView.bounds.height, 56 + 2 * 8 - 0.5)
        XCTAssertEqual(thumbnail.frame.size, CGSize(width: 56, height: 56))
        XCTAssertEqual(thumbnail.frame.maxX, cardView.bounds.width - 8, accuracy: 0.5, "the thumbnail sits at the trailing edge")
        XCTAssertLessThanOrEqual(title.convert(title.bounds, to: cardView).maxX, thumbnail.frame.minX - 10 + 0.5, "the text stays beside it")
    }

    // The cell's own recognizer (whose delegate is `cell`), made to report the touch at `PinnedTouch.at`.
    private func recognizer<R: UIGestureRecognizer>(_ kind: R.Type, on view: UIView, of cell: UIView, pinnedAs pinned: AnyClass) throws -> R {
        let found = try XCTUnwrap(view.gestureRecognizers?.first { type(of: $0) == kind && $0.delegate === cell } as? R, "\(kind) on the bubble")
        object_setClass(found, pinned)
        return found
    }

    func testTypingIsTheLastItemBelowTheNewestMessage() throws {
        let typing = TimelineTyping(author: nil, colorKey: "alex@preview.local", accessibilityLabel: TypingTracker.description(["Alex"]))
        var shown = [TimelineMessage(id: "mine", body: "See you at ten", isOutgoing: true, isStarred: false, sentAt: sentAt, status: .serverAccepted),
                     TimelineMessage(id: "newest", body: "Ten it is ☕️", isOutgoing: false, isStarred: false, sentAt: sentAt)]

        func indicator() throws -> CGRect {
            let last = IndexPath(item: collectionView.numberOfItems(inSection: 0) - 1, section: 0)
            let view = try XCTUnwrap(descendants(of: try cell(at: last).contentView).first { $0.accessibilityIdentifier == "typingIndicator" },
                                     "the last item is the typing bubble")
            XCTAssertTrue(view.isAccessibilityElement)
            XCTAssertEqual(view.accessibilityLabel, "Alex is typing…")
            return view.convert(view.bounds, to: collectionView)
        }

        show(shown, typing: typing)
        let first = try indicator()
        XCTAssertEqual(first.height, 40, accuracy: 0.5)
        XCTAssertEqual(first.minX, 16, accuracy: 0.5, "a received-style bubble on the leading side")
        XCTAssertGreaterThan(first.minY, try bubble("newest").maxY)

        // A message arriving while they type lands above the dots, which stay last and keep their size.
        shown.append(TimelineMessage(id: "arrived", body: "Almost there", isOutgoing: false, isStarred: false, sentAt: sentAt))
        show(shown, typing: typing)
        let after = try indicator()
        XCTAssertEqual(after.height, first.height, accuracy: 0.5)
        XCTAssertGreaterThan(after.minY, try bubble("arrived").maxY)
    }

    // A jump's highlight pads the message (author line, bubble and pills) by the same amount above and below, leaves the
    // day header out and meets the neighbouring bubbles without covering them, wherever the message sits in its run.
    func testTheJumpHighlightPadsTheMessageEquallyAndLeavesTheDayHeaderOut() throws {
        func received(_ id: String, reactions: [TimelineReaction] = []) -> TimelineMessage {
            TimelineMessage(id: id, body: "Received \(id)", isOutgoing: false, isStarred: false, sentAt: sentAt, reactions: reactions, author: "Alex")
        }
        func own(_ id: String) -> TimelineMessage {
            TimelineMessage(id: id, body: "Sent \(id)", isOutgoing: true, isStarred: false, sentAt: sentAt, status: .serverAccepted)
        }
        let ids = ["first", "middle", "reacted", "own", "own-last"]
        show([received("first"), received("middle"), received("reacted", reactions: [TimelineReaction(emoji: "👍", count: 2, isSelected: false)]),
              own("own"), own("own-last")])

        var placed: [(id: String, band: CGRect, bubble: CGRect)] = []
        for id in ids {
            let content = try cell(at: XCTUnwrap(dataSource?.indexPath(for: id))).contentView
            func frame(_ view: UIView) -> CGRect { view.convert(view.bounds, to: collectionView) }
            let labels = content.subviews.compactMap { $0 as? UILabel }.filter { !$0.isHidden && !($0.text ?? "").isEmpty }
            let band = frame(try XCTUnwrap(content.subviews.first { $0 is TimelineHighlightView }))
            let bubble = try bubble(id)
            var message = bubble
            for author in labels where author.text == "Alex" { message = message.union(frame(author)) }
            // The emoji sits in a stack inside the pill.
            for emoji in descendants(of: content).compactMap({ $0 as? UILabel }) where emoji.text == "👍" {
                message = message.union(frame(try XCTUnwrap(emoji.superview?.superview)))
            }
            XCTAssertEqual(band.minX, 0, "edge to edge: \(id)")
            XCTAssertEqual(band.width, collectionView.bounds.width, "edge to edge: \(id)")
            XCTAssertGreaterThan(message.minY - band.minY, 0, id)
            XCTAssertEqual(message.minY - band.minY, band.maxY - message.maxY, accuracy: 0.5, "equal padding: \(id)")
            let headers = labels.filter { $0.accessibilityTraits.contains(.header) }
            XCTAssertEqual(headers.isEmpty, id != "first", "only the first message is under the day header")
            for header in headers {
                XCTAssertGreaterThanOrEqual(band.minY, frame(header).maxY, "below the day header: \(id)")
            }
            placed.append((id, band, bubble))
        }
        for (above, below) in zip(placed, placed.dropFirst()) {
            XCTAssertLessThanOrEqual(above.band.maxY, below.bubble.minY + 0.5, "\(above.id) leaves \(below.id) uncovered")
            XCTAssertGreaterThanOrEqual(below.band.minY, above.bubble.maxY - 0.5, "\(below.id) leaves \(above.id) uncovered")
        }
    }

    // Only a quote with a message to show takes the tap, over at least 44 pt, and VoiceOver offers it as an action. The
    // jump lands on the quoted message with it in view and lit.
    func testATapOnAQuoteShowsTheQuotedMessage() async throws {
        let history = QuoteHistory()
        let started = expectation(description: "filters close first")
        controller.setChat(history.messagesLoadedFor ?? "", history: history, onShowQuote: { started.fulfill() })
        var shown = (0..<40).map { TimelineMessage(id: "m\($0)", body: "Message \($0)", isOutgoing: false, isStarred: false, sentAt: sentAt) }
        shown.append(TimelineMessage(id: "plain", body: "Quoted from text", isOutgoing: true, isStarred: false, sentAt: sentAt,
                                     reply: TimelineReply(author: "Alex", body: "Something")))
        shown.append(TimelineMessage(id: "reply", body: "Yes, that one", isOutgoing: true, isStarred: false, sentAt: sentAt,
                                     reply: TimelineReply(author: "Alex", body: "Message 0", messageID: "wire-m0")))
        show(shown)

        XCTAssertFalse(actions(try speaker("plain")).contains(MessageActionMenu.showQuoteTitle), "no message to show")
        XCTAssertTrue(actions(try speaker("reply")).contains(MessageActionMenu.showQuoteTitle))
        let replyCell = try cell(at: XCTUnwrap(dataSource?.indexPath(for: "reply")))
        let bubble = try XCTUnwrap(try speaker("reply").superview)
        let quote = try XCTUnwrap(descendants(of: bubble).first { $0.layer.cornerRadius == 12 && !$0.isHidden })
        let taps = bubble.gestureRecognizers?.filter { type(of: $0) == UITapGestureRecognizer.self && $0.delegate === replyCell } ?? []
        let tap = try XCTUnwrap(taps.last as? UITapGestureRecognizer)
        object_setClass(tap, PinnedTap.self)
        PinnedTouch.at = (CGPoint(x: quote.frame.midX, y: quote.frame.maxY + 30), bubble)
        XCTAssertFalse(replyCell.gestureRecognizerShouldBegin(tap), "the text below is not the quote's")
        PinnedTouch.at = (CGPoint(x: quote.frame.midX, y: quote.frame.midY - 21), bubble)
        XCTAssertTrue(replyCell.gestureRecognizerShouldBegin(tap), "44 pt around the quote's middle")
        let landed = sight("the quoted message is in view and lit") {
            self.collectionView.layoutIfNeeded()
            guard let path = self.dataSource?.indexPath(for: "m0"), let original = self.collectionView.cellForItem(at: path) else { return false }
            return self.collectionView.bounds.contains(original.frame)
                && original.contentView.subviews.contains { $0 is TimelineHighlightView && $0.alpha == 1 }
        }
        tap.state = .ended
        await fulfillment(of: [started, landed], timeout: 30)
        PinnedTouch.at = nil
    }
}

extension TimelineCellSemanticsTests {
    // Looks on every turn of the main queue until the test ends, so a state that only later work on that queue takes away
    // is seen however slow the machine is.
    private func sight(_ what: String, _ holds: @escaping @MainActor () -> Bool) -> XCTestExpectation {
        let seen = expectation(description: what)
        look(for: seen, holds)
        return seen
    }

    private func look(for seen: XCTestExpectation, _ holds: @escaping @MainActor () -> Bool) {
        guard window != nil else { return }
        if holds() { seen.fulfill() } else { DispatchQueue.main.async { self.look(for: seen, holds) } }
    }
}

@MainActor private final class QuoteHistory: TimelineHistory {
    let accountID = "me@example.org"
    let messagesLoadedFor: String? = "alex@example.org"
    let oldestLoadedMessageID: String? = "m0"
    let openUnread = OpenChatUnread()
    let openChatRevision = 0
    func hasLoaded(_ messageID: String) -> Bool { messageID.hasPrefix("m") }
    func showMessages(around messageID: String) { XCTFail("the message is there") }
    func requestEarlierHistory() -> Bool { false }
    func isBackfilling(chat: String) -> Bool { false }
    func quotedMessageID(_ reference: String, in chatID: String) -> String? { ["wire-m0", "m0"].contains(reference) ? "m0" : nil }
    func timelineFollowsNewest(_ follows: Bool) {}
    func messageIsMissing() { XCTFail("the message is there") }
}

@MainActor private enum PinnedTouch {
    static var at: (point: CGPoint, view: UIView)?
    static func location(in view: UIView?) -> CGPoint { at.map { $0.view.convert($0.point, to: view) } ?? .zero }
}

// Subclasses without storage, so an existing recognizer can take one on with `object_setClass`.
private final class PinnedTap: UITapGestureRecognizer {
    override func location(in view: UIView?) -> CGPoint { PinnedTouch.location(in: view) }
}

private final class PinnedPress: UILongPressGestureRecognizer {
    override func location(in view: UIView?) -> CGPoint { PinnedTouch.location(in: view) }
}

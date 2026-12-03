import UIKit
import XCTest
@testable import HausXMPP

// Photos and videos fill their bubbles edge to edge, as in WhatsApp. The bubble's invariants (`TimelineCellSemanticsTests`)
// hold for them too: the footer stays inside the bubble and never moves on starring, and pills clear the footer.
@MainActor
final class MediaBubbleCellTests: XCTestCase {
    private let controller = ConversationTimelineController()
    private var window: UIWindow?
    private var collectionView = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())
    private let sentAt = Date(timeIntervalSince1970: 1_789_380_000)

    override func setUp() async throws {
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        collectionView = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        self.window = window
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        try await super.tearDown()
    }

    private var dataSource: UICollectionViewDiffableDataSource<Int, String>? { collectionView.dataSource as? UICollectionViewDiffableDataSource<Int, String> }

    private func show(_ messages: [TimelineMessage]) {
        controller.update(messages: messages, typing: nil, onToggleStar: { _ in }, onOpenEncryption: {})
        collectionView.layoutIfNeeded()
    }

    private func descendants(of view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }

    private func cell(_ id: String) throws -> UICollectionViewCell {
        try XCTUnwrap(collectionView.cellForItem(at: try XCTUnwrap(dataSource?.indexPath(for: id), id)), "\(id) is on screen")
    }

    // The visible view carrying the message's actions: its caption, or the media when there is none.
    private func speaker(_ id: String) throws -> UIView {
        let speakers = descendants(of: try cell(id).contentView)
            .filter { $0.isAccessibilityElement && !$0.isHidden && !($0.accessibilityCustomActions ?? []).isEmpty }
        XCTAssertEqual(speakers.count, 1, "\(id) has one element speaking for it")
        return try XCTUnwrap(speakers.first, "\(id) can be reached by VoiceOver")
    }

    private func bubble(_ id: String) throws -> CGRect {
        let bubble = try XCTUnwrap(try speaker(id).superview)
        return bubble.convert(bubble.bounds, to: collectionView)
    }

    private func frame(_ view: UIView, in bubble: UIView) -> CGRect { view.convert(view.bounds, to: bubble) }

    // The bubble's parts round a photo or video: the media itself, the footer, the scrim behind the footer's ink.
    private func mediaParts(_ id: String) throws -> (bubble: UIView, media: UIView, footer: UIStackView, scrim: UIView?) {
        let bubble = try XCTUnwrap(try speaker(id).superview)
        let media = try XCTUnwrap(descendants(of: bubble).first { $0 is UIImageView && !$0.isHidden && $0.bounds.width > 100 }, "\(id) shows its media")
        let footer = try XCTUnwrap(bubble.subviews.first { $0 is UIStackView } as? UIStackView, "\(id) has a footer")
        let scrim = media.superview?.subviews.first { $0 is MediaScrimView && !$0.isHidden }
        return (bubble, media, footer, scrim)
    }

    // The ink's own width: the visible parts at their natural widths, with the stack's spacing between them.
    private func inkWidth(_ footer: UIStackView) -> CGFloat {
        let shown = footer.arrangedSubviews.filter { !$0.isHidden && $0.alpha > 0 }
        return shown.map(\.intrinsicContentSize.width).reduce(0, +) + CGFloat(max(0, shown.count - 1)) * footer.spacing
    }

    // A scrim hugs its ink with the overlay's padding on every side.
    private func assertHugs(_ scrim: CGRect, ink: CGRect, inkWidth: CGFloat, _ name: String, line: UInt = #line) {
        let padding = MediaOverlay.padding
        XCTAssertEqual(scrim.width, inkWidth + 2 * padding.width, accuracy: 0.5, "the scrim hugs its ink: \(name)", line: line)
        XCTAssertEqual(ink.minX - scrim.minX, padding.width, accuracy: 0.5, "leading padding: \(name)", line: line)
        XCTAssertEqual(scrim.maxX - ink.maxX, padding.width, accuracy: 0.5, "trailing padding: \(name)", line: line)
        XCTAssertEqual(ink.minY - scrim.minY, padding.height, accuracy: 0.5, "top padding: \(name)", line: line)
        XCTAssertEqual(scrim.maxY - ink.maxY, padding.height, accuracy: 0.5, "bottom padding: \(name)", line: line)
    }

    // As in WhatsApp: a captionless photo fills its bubble, the time row over its bottom-trailing corner on a scrim that
    // hugs the time, star and receipt. A star grows the scrim leftward, moving neither time, receipt nor bubble, and
    // reaction pills overlap only the photo's bottom edge, clear of the footer.
    func testACaptionlessPhotoFillsItsBubbleUnderTheFooter() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        for isOutgoing in [true, false] {
            let name = isOutgoing ? "own" : "received"
            let photo = { (starred: Bool, reactions: [TimelineReaction]) in
                TimelineMessage(id: "photo", body: "", isOutgoing: isOutgoing, isStarred: starred,
                                attachment: TimelineAttachment(name: "IMG_0001.jpg", mediaType: "image/jpeg", size: 120_000, width: 1200, height: 900,
                                                               localURL: file),
                                sentAt: self.sentAt, status: isOutgoing ? .serverAccepted : nil, reactions: reactions)
            }
            show([photo(false, [])])
            let parts = try mediaParts("photo")
            let bubble = parts.bubble.bounds
            let media = frame(parts.media, in: parts.bubble)
            XCTAssertEqual(media.minX, 0, accuracy: 0.5, name)
            XCTAssertEqual(media.maxX, bubble.maxX, accuracy: 0.5, name)
            XCTAssertEqual(media.minY, 0, accuracy: 0.5, name)
            XCTAssertEqual(media.maxY, bubble.maxY, accuracy: 0.5, "down to the bubble's bottom edge: \(name)")
            let footer = parts.footer.frame
            XCTAssertTrue(media.contains(footer), "the footer lies over the photo: \(name)")
            XCTAssertEqual(footer.maxX, bubble.maxX - 12, accuracy: 0.5, name)
            XCTAssertEqual(footer.maxY, bubble.maxY - 8, accuracy: 0.5, name)
            let scrim = try XCTUnwrap(parts.scrim, "a scrim behind the footer: \(name)")
            XCTAssertTrue(frame(scrim, in: parts.bubble).contains(footer), name)
            XCTAssertTrue(media.contains(frame(scrim, in: parts.bubble)), name)
            let ink = try XCTUnwrap(parts.footer.arrangedSubviews.first { $0 is UILabel } as? UILabel)
            XCTAssertEqual(ink.textColor, .white, name)
            let shown = parts.footer.arrangedSubviews.filter { !$0.isHidden }
            XCTAssertEqual(shown.count, isOutgoing ? 2 : 1, "the time, and the receipt on an own photo: \(name)")
            XCTAssertTrue(shown.first is UILabel, "nothing before the time: \(name)")
            assertHugs(frame(scrim, in: parts.bubble), ink: footer, inkWidth: inkWidth(parts.footer), name)
            let still = (bubble: try self.bubble("photo"), scrim: frame(scrim, in: parts.bubble),
                         ink: parts.footer.arrangedSubviews.dropFirst().map { frame($0, in: parts.bubble) })

            show([photo(true, [])])
            let starred = try mediaParts("photo")
            let starredScrim = frame(try XCTUnwrap(starred.scrim), in: starred.bubble)
            XCTAssertEqual(try self.bubble("photo"), still.bubble, "starring keeps the bubble: \(name)")
            XCTAssertEqual(starred.footer.arrangedSubviews.dropFirst().map { frame($0, in: starred.bubble) }, still.ink,
                           "and the time and receipt: \(name)")
            XCTAssertEqual(starredScrim.maxX, still.scrim.maxX, accuracy: 0.5, "the scrim keeps its trailing edge: \(name)")
            XCTAssertLessThan(starredScrim.minX, still.scrim.minX, "and grows leftward for the star: \(name)")
            XCTAssertEqual(starred.footer.arrangedSubviews.filter { !$0.isHidden }.count, shown.count + 1, name)
            assertHugs(starredScrim, ink: starred.footer.frame, inkWidth: inkWidth(starred.footer), "starred \(name)")
            XCTAssertTrue(starred.bubble.bounds.insetBy(dx: 12, dy: 0).contains(starred.footer.frame), "inside the bubble: \(name)")

            show([photo(false, [TimelineReaction(emoji: "👍", count: 2, isSelected: false)])])
            let reacted = try mediaParts("photo")
            let content = try cell("photo").contentView
            let pill = try XCTUnwrap(descendants(of: content).first { $0 is ReactionPill }, name)
            let pillFrame = pill.convert(pill.bounds, to: reacted.bubble)
            XCTAssertEqual(try self.bubble("photo").width, still.bubble.width, "pills never widen it: \(name)")
            XCTAssertGreaterThanOrEqual(pillFrame.minY, reacted.footer.frame.maxY, "clear of the footer: \(name)")
            XCTAssertGreaterThanOrEqual(pillFrame.minY, frame(try XCTUnwrap(reacted.scrim), in: reacted.bubble).maxY, "and its scrim: \(name)")
            XCTAssertLessThan(pillFrame.minY, frame(reacted.media, in: reacted.bubble).maxY, "overlapping the photo's bottom edge: \(name)")
        }
    }

    // With a caption the photo spans the bubble's width from its top, and the caption and footer follow it inside the
    // bubble's padding. Under a quote the quote keeps its padding and the photo starts below it.
    func testACaptionedPhotoSpansTheBubbleAboveItsCaption() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        let attachment = TimelineAttachment(name: "pier.jpg", mediaType: "image/jpeg", size: 120_000, width: 900, height: 1200, localURL: file)
        show([TimelineMessage(id: "captioned", body: "The pier at golden hour", isOutgoing: false, isStarred: false, attachment: attachment, sentAt: sentAt),
              TimelineMessage(id: "quoted", body: "This one", isOutgoing: true, isStarred: false, attachment: attachment, sentAt: sentAt,
                              status: .serverAccepted, reply: TimelineReply(author: "Alex", body: "Which photo?"))])
        for id in ["captioned", "quoted"] {
            let parts = try mediaParts(id)
            let text = try XCTUnwrap(try speaker(id) as? UITextView, id)
            let media = frame(parts.media, in: parts.bubble)
            XCTAssertEqual(media.minX, 0, accuracy: 0.5, id)
            XCTAssertEqual(media.width, parts.bubble.bounds.width, accuracy: 0.5, id)
            XCTAssertEqual(parts.bubble.bounds.width, 280, accuracy: 0.5, id)
            XCTAssertNil(parts.scrim, "the footer sits below with the caption: \(id)")
            XCTAssertEqual(text.frame.minY, media.maxY, accuracy: 0.5, "the caption follows the photo: \(id)")
            XCTAssertEqual(text.textContainerInset.top, 10, "inside the bubble's padding: \(id)")
            XCTAssertGreaterThanOrEqual(parts.footer.frame.minY, text.frame.maxY - 3, id)
            XCTAssertLessThan(media.maxY, parts.bubble.bounds.maxY - 20, id)
        }
        let quoted = try mediaParts("quoted")
        let quote = try XCTUnwrap(descendants(of: quoted.bubble).first { $0.layer.cornerRadius == 12 && !$0.isHidden })
        XCTAssertEqual(quote.frame.minX, 8, accuracy: 0.5, "the quote keeps its padding")
        XCTAssertEqual(frame(quoted.media, in: quoted.bubble).minY, quote.frame.maxY + 8, accuracy: 0.5, "the photo starts below the quote")
        XCTAssertEqual(frame(try mediaParts("captioned").media, in: try mediaParts("captioned").bubble).minY, 0, accuracy: 0.5, "and otherwise at the top")
    }

    // A captionless video shows its length bottom-leading on the footer's line, the footer trailing, and a play mark in
    // the middle that VoiceOver skips; its label says how long it runs.
    func testACaptionlessVideoShowsItsLengthBesideTheFooter() async throws {
        let clip = await DemoMedia.clipMP4(.ferry, width: 320, height: 180, seconds: 2)
        let data = try XCTUnwrap(clip, "the simulator encodes a clip")
        // No extension, as after a link without one: the media type alone says it is a video.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let length = await AttachmentThumbnails.duration(for: file, mediaType: "video/mp4")
        let seconds = try XCTUnwrap(length)
        show([TimelineMessage(id: "video", body: "", isOutgoing: true, isStarred: false,
                              attachment: TimelineAttachment(name: "ferry.mp4", mediaType: "video/mp4", size: data.count, width: 320, height: 180,
                                                             localURL: file),
                              sentAt: sentAt, status: .serverAccepted)])
        let parts = try mediaParts("video")
        let badge = try XCTUnwrap(descendants(of: parts.bubble).first { $0 is MediaDurationBadge && !$0.isHidden }, "the length shows")
        let shownLength = try XCTUnwrap(descendants(of: badge).compactMap { $0 as? UILabel }.first)
        XCTAssertEqual(shownLength.text, MediaDuration.label(seconds))
        let badgeFrame = frame(badge, in: parts.bubble), footer = parts.footer.frame
        let scrim = frame(try XCTUnwrap(parts.scrim), in: parts.bubble)
        XCTAssertEqual(badgeFrame.minX, 12 - MediaOverlay.padding.width, accuracy: 0.5, "bottom-leading")
        XCTAssertEqual(badgeFrame.midY, footer.midY, accuracy: 0.5, "on the footer's line")
        XCTAssertLessThan(badgeFrame.maxX, scrim.minX, "the length and the footer never meet")
        assertHugs(scrim, ink: footer, inkWidth: inkWidth(parts.footer), "the footer")
        let badgeInk = try XCTUnwrap(badge.subviews.first { $0 is UIStackView } as? UIStackView)
        assertHugs(badgeFrame, ink: frame(badgeInk, in: parts.bubble), inkWidth: inkWidth(badgeInk), "the length")
        XCTAssertTrue(frame(parts.media, in: parts.bubble).contains(badgeFrame))
        let play = try XCTUnwrap(descendants(of: parts.bubble).first { $0 is MediaPlayGlyph && !$0.isHidden }, "a play mark")
        XCTAssertEqual(frame(play, in: parts.bubble).midX, parts.bubble.bounds.midX, accuracy: 0.5)
        XCTAssertEqual(frame(play, in: parts.bubble).midY, frame(parts.media, in: parts.bubble).midY, accuracy: 0.5)
        XCTAssertFalse(play.isUserInteractionEnabled, "a tap on it opens the video as anywhere else")
        XCTAssertTrue(play.accessibilityElementsHidden)
        XCTAssertTrue(badge.accessibilityElementsHidden)
        let label = try XCTUnwrap(try speaker("video").accessibilityLabel)
        XCTAssertTrue(label.hasPrefix("You, Video, \(MediaDuration.spokenLabel(seconds)), ferry.mp4"), label)
    }

    // A direct chat's bubbles show no author, so only VoiceOver names the contact.
    func testARenamedContactIsNamedAnewOnTheBubblesOnScreen() throws {
        let photo = TimelineAttachment(name: "IMG_0001.jpg", mediaType: "image/jpeg", size: 120_000, width: 1200, height: 900)
        for name in ["Alex", "Alex Jansen"] {
            show([TimelineMessage(id: "text", body: "Ten it is", isOutgoing: false, isStarred: false, sentAt: sentAt, contactName: name),
                  TimelineMessage(id: "photo", body: "", isOutgoing: false, isStarred: false, attachment: photo, sentAt: sentAt, contactName: name)])
            for (id, opening) in [("text", "\(name): Ten it is, "), ("photo", "\(name), Photo IMG_0001.jpg")] {
                let label = try speaker(id).accessibilityLabel ?? "no label"
                XCTAssertTrue(label.hasPrefix(opening), label)
            }
        }
    }
}

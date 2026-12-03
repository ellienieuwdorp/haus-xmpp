import AppKit
import XCTest
@testable import HausXMPP

// Photos and videos fill their bubbles edge to edge, as on the iPhone (`MediaBubbleCellTests`), and keep the bubble's
// invariants (`MacTimelineCellTests`). Cells are laid out from their row record in no window.
@MainActor
final class MacMediaBubbleTests: XCTestCase {
    private let context = MacTimelineCellContext()
    private let sentAt = Date(timeIntervalSince1970: 1_789_380_000)
    private let width: CGFloat = 700

    override func tearDown() async throws {
        XCTAssertEqual(NSApp.windows.filter(\.isVisible).count, 0, "no window was shown")
        XCTAssertFalse(NSApp.isActive)
        try await super.tearDown()
    }

    private func message(_ id: String, body: String, outgoing: Bool, starred: Bool, reactions: [TimelineReaction]) -> TimelineMessage {
        TimelineMessage(id: id, body: body, isOutgoing: outgoing, isStarred: starred, sentAt: sentAt, status: outgoing ? .displayed : nil,
                        reactions: reactions, canReact: true)
    }

    private func record(_ message: TimelineMessage, width: CGFloat) -> MacRowLayout {
        let row = TimelineRow(message: message, dateHeader: nil, startsRun: true, endsRun: true)
        let input = MacBubbleTextBuilder.input(row, revision: 0, isGroup: false, accent: context.accent, body: MacTimelineMetrics.shared.body)
        return MacRowMeasurer(metrics: .shared, sizer: MacExtrasSizer(), natural: MacNaturalWidths()).layout(input, tableWidth: width)
    }

    private func cell(_ message: TimelineMessage) -> MacTimelineMessageCell {
        let layout = record(message, width: width)
        let cell = MacTimelineMessageCell(drawsWhole: layout.drawsWhole, context: context)
        cell.frame = CGRect(x: 0, y: 0, width: width, height: layout.height)
        cell.configure(layout, message: message)
        cell.layoutSubtreeIfNeeded()
        return cell
    }

    private func part<View: NSView>(_ kind: View.Type, of cell: MacTimelineMessageCell) throws -> View {
        try XCTUnwrap(cell.subviews.compactMap { $0 as? View }.first, "\(kind)")
    }

    private func footerPlacement(_ cell: MacTimelineMessageCell) throws -> MacFooterView.Placement {
        let footer = try part(MacFooterView.self, of: cell)
        return MacFooterView.placement(footer.content, in: footer.bounds, metrics: .shared)
    }

    private func label(_ outgoing: Bool) -> String { outgoing ? "own" : "received" }

    // The ink's own width: the star when starred, the time and the receipt's slot, 4 pt apart.
    private func inkWidth(_ message: TimelineMessage) -> CGFloat {
        let metrics = MacTimelineMetrics.shared
        var parts = [MacTimelineMetrics.lineWidth(message.footerText, metrics.caption2)]
        if message.statusGlyph != nil { parts.append(MacTimelineMetrics.statusSlot.width) }
        if message.isStarred { parts.append(metrics.starSize.width) }
        return parts.reduce(0, +) + CGFloat(parts.count - 1) * 4
    }

    // The scrim hugs its ink with the overlay's padding on every side.
    private func assertHugs(_ placement: MacFooterView.Placement, bounds: CGRect, inkWidth: CGFloat, _ name: String,
                            line: UInt = #line) throws {
        let padding = MediaOverlay.padding
        let scrim = try XCTUnwrap(placement.scrim, name, line: line)
        let ink = [placement.star, placement.text, placement.glyph].compactMap { $0 }.reduce(CGRect.null) { $0.union($1) }
        XCTAssertEqual(scrim.width, inkWidth + 2 * padding.width, accuracy: 0.5, "the scrim hugs its ink: \(name)", line: line)
        XCTAssertEqual(ink.minX - scrim.minX, padding.width, accuracy: 0.5, "leading padding: \(name)", line: line)
        XCTAssertEqual(scrim.maxX - ink.maxX, padding.width, accuracy: 0.5, "trailing padding: \(name)", line: line)
        XCTAssertEqual(scrim.height, MacTimelineMetrics.shared.footerHeight + 2 * padding.height, accuracy: 0.5, name, line: line)
        XCTAssertEqual(scrim.midY, ink.midY, accuracy: 0.5, "the ink sits mid-scrim: \(name)", line: line)
        XCTAssertTrue(bounds.contains(scrim), name, line: line)
    }

    private func photo(_ id: String = "p", body: String = "", outgoing: Bool, starred: Bool = false, reactions: [TimelineReaction] = [],
                       file: URL? = nil, mediaType: String = "image/jpeg") -> TimelineMessage {
        var photo = message(id, body: body, outgoing: outgoing, starred: starred, reactions: reactions)
        photo.attachment = TimelineAttachment(name: mediaType.hasPrefix("video/") ? "clip.mp4" : "p.jpg", mediaType: mediaType, size: 1_000,
                                              width: 1200, height: 900, localURL: file)
        return photo
    }

    // As on the iPhone: a captionless photo fills its bubble, the time row over its bottom-trailing corner at the 12 pt
    // inset on a scrim that hugs the time, star and receipt. A star grows the scrim leftward, moving neither time,
    // receipt nor bubble, and reaction pills overlap only the photo's bottom edge, clear of the footer and its scrim.
    func testACaptionlessPhotoFillsItsBubbleUnderTheFooter() throws {
        for outgoing in [true, false] {
            let name = label(outgoing)
            let plain = cell(photo(outgoing: outgoing))
            let bubble = plain.bubble.frame
            let layout = try XCTUnwrap(plain.layoutRecord)
            XCTAssertEqual(try XCTUnwrap(layout.extrasFrame), layout.bubbleFrame, "the media is the bubble: \(name)")
            let footer = try part(MacFooterView.self, of: plain)
            XCTAssertTrue(footer.content.overMedia, name)
            XCTAssertTrue(bubble.contains(footer.frame), name)
            let placement = try footerPlacement(plain)
            func inCell(_ rect: CGRect?) throws -> CGRect { try XCTUnwrap(rect).offsetBy(dx: footer.frame.minX, dy: footer.frame.minY) }
            let ink = try [placement.text, placement.glyph].compactMap { $0 }.map { try inCell($0) }
            XCTAssertEqual(ink.count, outgoing ? 2 : 1, name)
            for part in ink {
                XCTAssertTrue(bubble.insetBy(dx: MacTimelineMetrics.bubblePaddingH, dy: 0).contains(part), "\(part) \(name)")
                XCTAssertLessThanOrEqual(part.maxY, bubble.maxY - MediaOverlay.bottomInset + 0.5, name)
                XCTAssertTrue(try inCell(placement.scrim).contains(part), "on the scrim: \(name)")
            }
            XCTAssertEqual(try XCTUnwrap(ink.max { $0.maxX < $1.maxX }).maxX, bubble.maxX - MacTimelineMetrics.bubblePaddingH, accuracy: 0.5, name)
            XCTAssertNil(placement.star, name)
            try assertHugs(placement, bounds: footer.bounds, inkWidth: inkWidth(photo(outgoing: outgoing)), name)

            let starredPhoto = photo(outgoing: outgoing, starred: true)
            let starred = cell(starredPhoto)
            let starredFooter = try part(MacFooterView.self, of: starred)
            let after = try footerPlacement(starred)
            XCTAssertEqual(starred.bubble.frame, bubble, "starring keeps the bubble: \(name)")
            XCTAssertEqual(starredFooter.frame, footer.frame, name)
            XCTAssertNotNil(after.star, name)
            XCTAssertEqual(after.text, placement.text, "and the time: \(name)")
            XCTAssertEqual(after.glyph, placement.glyph, "and the receipt: \(name)")
            let scrim = try XCTUnwrap(placement.scrim), starredScrim = try XCTUnwrap(after.scrim)
            XCTAssertEqual(starredScrim.maxX, scrim.maxX, accuracy: 0.5, "the scrim keeps its trailing edge: \(name)")
            XCTAssertLessThan(starredScrim.minX, scrim.minX, "and grows leftward for the star: \(name)")
            XCTAssertTrue(starredScrim.contains(try XCTUnwrap(after.star)), name)
            try assertHugs(after, bounds: starredFooter.bounds, inkWidth: inkWidth(starredPhoto), "starred \(name)")
            XCTAssertTrue(bubble.insetBy(dx: MacTimelineMetrics.bubblePaddingH - MediaOverlay.padding.width, dy: 0)
                .contains(starredScrim.offsetBy(dx: starredFooter.frame.minX, dy: starredFooter.frame.minY)), "inside the bubble: \(name)")

            let reacted = cell(photo(outgoing: outgoing, reactions: [TimelineReaction(emoji: "👍", count: 2, isSelected: false)]))
            let pills = try part(MacReactionsView.self, of: reacted).frame
            let reactedFooter = try part(MacFooterView.self, of: reacted)
            XCTAssertEqual(reacted.bubble.frame, bubble, name)
            XCTAssertGreaterThanOrEqual(pills.minY, reactedFooter.frame.maxY, "clear of the footer and its scrim: \(name)")
            XCTAssertLessThan(pills.minY, reacted.bubble.frame.maxY, "overlapping the photo's bottom edge: \(name)")
        }
    }

    // With a caption the photo spans the bubble from its top and the caption follows inside the bubble's padding; under a
    // quote it starts below the quote.
    func testACaptionedPhotoSpansTheBubbleAboveItsCaption() throws {
        for outgoing in [true, false] {
            let name = label(outgoing)
            let layout = record(photo(body: "The pier at golden hour", outgoing: outgoing), width: width)
            let extras = try XCTUnwrap(layout.extrasFrame), text = try XCTUnwrap(layout.textFrame)
            XCTAssertEqual(extras.minY, layout.bubbleFrame.minY, name)
            XCTAssertEqual(extras.width, layout.bubbleFrame.width, name)
            XCTAssertEqual(text.minY, extras.maxY + MacTimelineMetrics.bubbleTop, accuracy: 0.01, "the caption keeps the bubble's padding: \(name)")
            XCTAssertGreaterThan(layout.footerFrame.minY, text.minY, name)
            XCTAssertEqual(layout.bubbleFrame.maxY, layout.footerFrame.maxY + MacTimelineMetrics.bubbleBottom, accuracy: 0.01, name)
            XCTAssertFalse(try part(MacFooterView.self, of: cell(photo(body: "The pier", outgoing: outgoing))).content.overMedia, name)
            var quoted = photo(body: "This one", outgoing: outgoing)
            quoted.reply = TimelineReply(author: "Alex", body: "Which photo?")
            let underQuote = record(quoted, width: width)
            XCTAssertGreaterThan(try XCTUnwrap(underQuote.textFrame).minY, try XCTUnwrap(layout.textFrame).minY, "below the quote: \(name)")
        }
    }

    // The footer lies over a captionless video too, and VoiceOver hears how long it runs.
    func testACaptionlessVideoSpeaksItsLength() async throws {
        let clip = await DemoMedia.clipMP4(.ferry, width: 320, height: 180, seconds: 2)
        let data = try XCTUnwrap(clip, "the encoder starts")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let length = await AttachmentThumbnails.duration(for: file, mediaType: "video/mp4")
        let seconds = try XCTUnwrap(length)
        let video = cell(photo(outgoing: false, file: file, mediaType: "video/mp4"))
        XCTAssertTrue(try part(MacFooterView.self, of: video).content.overMedia)
        let spoken = video.element.accessibilityLabel() ?? ""
        XCTAssertTrue(spoken.hasPrefix("Contact, Video, \(MediaDuration.spokenLabel(seconds)), clip.mp4"), spoken)
    }
}

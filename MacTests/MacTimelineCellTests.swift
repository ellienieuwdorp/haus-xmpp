import AppKit
import XCTest
@testable import HausXMPP

// The Mac counterpart of the iPhone's `TimelineCellSemanticsTests`. Cells are laid out from their row record as the
// table does, but in no window: nothing here is ever on screen.
@MainActor
final class MacTimelineCellTests: XCTestCase {
    private let context = MacTimelineCellContext()
    private let sentAt = Date(timeIntervalSince1970: 1_789_380_000)
    private let width: CGFloat = 700
    private let side = MacTimelineMetrics.sidePadding

    override func tearDown() async throws {
        XCTAssertEqual(NSApp.windows.filter(\.isVisible).count, 0, "no window was shown")
        XCTAssertFalse(NSApp.isActive)
        try await super.tearDown()
    }

    private func message(_ id: String = "m", body: String = "Ok", outgoing: Bool, starred: Bool = false,
                         reactions: [TimelineReaction] = [], edited: Bool = false, timed: Bool = true) -> TimelineMessage {
        TimelineMessage(id: id, body: body, isOutgoing: outgoing, isStarred: starred, sentAt: timed ? sentAt : nil,
                        status: outgoing ? .displayed : nil, reactions: reactions, canReact: true, isEdited: edited)
    }

    private func input(_ message: TimelineMessage) -> MacRowInput {
        let row = TimelineRow(message: message, dateHeader: nil, startsRun: true, endsRun: true)
        return MacBubbleTextBuilder.input(row, revision: 0, isGroup: false, accent: context.accent, body: MacTimelineMetrics.shared.body)
    }

    // The main thread's measurer, which sizes the extras as the table does for rows in sight.
    private func measurer() -> MacRowMeasurer { MacRowMeasurer(metrics: .shared, sizer: MacExtrasSizer(), natural: MacNaturalWidths()) }

    // A fresh measurer each time: its natural-width cache is per revision, and a cached width would hide a change.
    private func record(_ message: TimelineMessage, width: CGFloat) -> MacRowLayout {
        measurer().layout(input(message), tableWidth: width)
    }

    private func capContent(_ width: CGFloat) -> CGFloat {
        MacTimelineMetrics.cap(contentWidth: width - 2 * side) - 2 * MacTimelineMetrics.bubblePaddingH
    }

    private func cell(_ message: TimelineMessage, width: CGFloat? = nil) -> MacTimelineMessageCell {
        let width = width ?? self.width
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

    private func render(_ view: NSView) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func png(_ view: NSView) throws -> Data { try XCTUnwrap(try render(view).representation(using: .png, properties: [:])) }

    private func label(_ outgoing: Bool) -> String { outgoing ? "own" : "received" }

    // Every footer reserves the star's slot.
    func testStarringKeepsTheBubbleAndItsFooterWhereTheyWere() throws {
        for outgoing in [true, false] {
            let plain = cell(message(outgoing: outgoing))
            let starred = cell(message(outgoing: outgoing, starred: true))
            XCTAssertEqual(starred.bubble.frame, plain.bubble.frame, label(outgoing))
            XCTAssertEqual(starred.textView.frame, plain.textView.frame, label(outgoing))
            XCTAssertEqual(try part(MacFooterView.self, of: starred).frame, try part(MacFooterView.self, of: plain).frame, label(outgoing))
            let before = try footerPlacement(plain), after = try footerPlacement(starred)
            XCTAssertNil(before.star)
            XCTAssertNotNil(after.star)
            XCTAssertEqual(after.text, before.text, "the time stays put: \(label(outgoing))")
            XCTAssertEqual(after.glyph, before.glyph, "the receipt stays put: \(label(outgoing))")
        }
    }

    // The narrowest bubble with the longest footer: its width comes from the footer alone.
    func testTimeStarAndReceiptStayInsideTheBubbleOnOneLine() throws {
        for outgoing in [true, false] {
            let cell = cell(message(body: "k", outgoing: outgoing, starred: true, edited: true))
            let bubble = cell.bubble.frame
            let footer = try part(MacFooterView.self, of: cell)
            XCTAssertTrue(bubble.insetBy(dx: MacTimelineMetrics.bubblePaddingH, dy: 0).contains(footer.frame), label(outgoing))
            XCTAssertGreaterThanOrEqual(footer.frame.minY, cell.textView.frame.maxY, "below the text: \(label(outgoing))")
            let placement = try footerPlacement(cell)
            let parts = [placement.star, placement.text, placement.glyph].compactMap { $0 }
            XCTAssertEqual(parts.count, outgoing ? 3 : 2, label(outgoing))
            for part in parts {
                XCTAssertGreaterThanOrEqual(part.minX, -0.5, "\(part) \(label(outgoing))")
                XCTAssertLessThanOrEqual(part.maxX, footer.bounds.width + 0.5, "\(part) \(label(outgoing))")
                XCTAssertEqual(part.midY, footer.bounds.midY, accuracy: 0.5, "one line: \(label(outgoing))")
            }
            XCTAssertEqual(try XCTUnwrap(parts.max { $0.maxX < $1.maxX }).maxX, footer.bounds.width, accuracy: 0.5, "trailing-aligned")
        }
    }

    // TextKit adds the font's leading below the last line, so the footer follows the last line less that leading, in
    // every script, and the bubble keeps its bottom padding under it.
    func testTheFooterFollowsTheLastLineLessTheFontsLeading() throws {
        let leading = max(0, MacTimelineMetrics.shared.body.leading)
        for body in ["Ok, see you there", "알겠어요, 거기서 봐요", "了解、そこで会いましょう"] {
            let layout = record(message(body: body, outgoing: false), width: width)
            let text = try XCTUnwrap(layout.textFrame, body)
            XCTAssertEqual(layout.footerFrame.minY, text.maxY - leading + MacTimelineMetrics.partSpacing, accuracy: 0.01, body)
            XCTAssertEqual(layout.bubbleFrame.maxY, layout.footerFrame.maxY + MacTimelineMetrics.bubbleBottom, accuracy: 0.01, body)
        }
    }

    // A peer may send a dozen distinct reactions to a short message: the ones that do not fit fold into one "+N" pill
    // that accounts for every reaction.
    func testManyReactionsStayOnScreenAndNeverWidenTheBubble() throws {
        let emoji = ["❤️", "👍", "😂", "😮", "😢", "🙏", "🎉", "🔥", "👀", "💯", "✨", "🤔"]
        let reactions = emoji.enumerated().map { TimelineReaction(emoji: $1, count: $0 < 3 ? 12 : 1, isSelected: false) }
        for width in [self.width, 360] {
            for outgoing in [true, false] {
                let name = "\(label(outgoing)) at \(width)"
                let bare = cell(message(outgoing: outgoing), width: width)
                let reacted = cell(message(outgoing: outgoing, reactions: reactions), width: width)
                XCTAssertEqual(reacted.bubble.frame, bare.bubble.frame, name)
                let layout = try XCTUnwrap(reacted.layoutRecord)
                let shown = layout.pills.filter { $0.emoji != nil }.count
                let folded = layout.pills.last.flatMap { $0.emoji == nil ? Int($0.count?.dropFirst() ?? "") : nil } ?? 0
                XCTAssertEqual(shown + folded, emoji.count, name)
                if width < self.width { XCTAssertGreaterThan(folded, 0, "a narrow window folds some: \(name)") }
                let pills = try part(MacReactionsView.self, of: reacted).frame
                XCTAssertGreaterThanOrEqual(pills.minX, side, name)
                XCTAssertLessThanOrEqual(pills.maxX, width - side, name)
            }
        }
    }

    // As in WhatsApp: off the bubble's outer bottom corner, over its bottom padding only, with room kept below.
    func testReactionPillsHangOffTheOuterBottomCornerBelowTheFooter() throws {
        for outgoing in [true, false] {
            let bare = cell(message(outgoing: outgoing))
            let reacted = cell(message(outgoing: outgoing, reactions: [TimelineReaction(emoji: "👍", count: 2, isSelected: false)]))
            let bubble = reacted.bubble.frame
            let pills = try part(MacReactionsView.self, of: reacted).frame
            let footer = try part(MacFooterView.self, of: reacted).frame
            XCTAssertTrue(try part(MacReactionsView.self, of: bare).isHidden)
            XCTAssertGreaterThanOrEqual(pills.minY, footer.maxY, "clear of the time, star and receipt: \(label(outgoing))")
            XCTAssertLessThan(pills.minY, bubble.maxY, "overlapping the bubble: \(label(outgoing))")
            XCTAssertGreaterThan(pills.maxY, bubble.maxY, "hanging below it: \(label(outgoing))")
            XCTAssertLessThanOrEqual(pills.maxY, reacted.bounds.height, "the row reserves the room: \(label(outgoing))")
            XCTAssertGreaterThan(reacted.bounds.height, bare.bounds.height, label(outgoing))
            if outgoing {
                XCTAssertEqual(pills.maxX, bubble.maxX - 10, accuracy: 0.5, "the trailing corner")
            } else {
                XCTAssertEqual(pills.minX, bubble.minX + 10, accuracy: 0.5, "the leading corner")
            }
            XCTAssertTrue(reacted.messageFrame.contains(pills), "VoiceOver's frame takes in the pills: \(label(outgoing))")
        }
    }

    func testTheOwnReactionGetsNoRingAndVoiceOverSaysItIsYours() throws {
        for outgoing in [true, false] {
            func reacted(_ yours: Bool, _ accent: AccentTheme) -> MacTimelineMessageCell {
                context.accent = accent
                return cell(message(outgoing: outgoing, reactions: [TimelineReaction(emoji: "👍", count: 2, isSelected: yours),
                                                                    TimelineReaction(emoji: "❤️", count: 1, isSelected: false)]))
            }
            let theirs = try png(try part(MacReactionsView.self, of: reacted(false, .indigo)))
            for accent in [AccentTheme.indigo, .crab] {
                let own = reacted(true, accent)
                XCTAssertEqual(try png(try part(MacReactionsView.self, of: own)), theirs, "drawn alike: \(label(outgoing)), \(accent)")
                let spoken = own.element.accessibilityLabel() ?? ""
                XCTAssertTrue(spoken.hasSuffix("2 thumbs up reactions, including you, 1 heart reaction"), spoken)
                let actions = own.accessibilityActions().map(\.name)
                XCTAssertTrue(actions.contains("Remove thumbs up reaction"), "\(actions)")
                XCTAssertTrue(actions.contains("Add heart reaction"), "\(actions)")
            }
            let drawn = try render(try part(MacReactionsView.self, of: reacted(false, .indigo)))
            let inked = (0..<drawn.pixelsWide).contains { x in (drawn.colorAt(x: x, y: drawn.pixelsHigh / 2)?.alphaComponent ?? 0) > 0 }
            XCTAssertTrue(inked, "the pills draw something")
        }
    }

    // Right-clicking the empty gutter beside a bubble opens nothing.
    func testTheContextMenuTargetsTheBubbleNotTheGutter() throws {
        for outgoing in [true, false] {
            let cell = cell(message(body: "See you at ten", outgoing: outgoing))
            let bubble = cell.bubble.frame
            XCTAssertEqual(outgoing ? bubble.maxX : bubble.minX, outgoing ? width - side : side, accuracy: 0.5, "\(label(outgoing)) side")
            let menu = try XCTUnwrap(cell.menu(at: NSPoint(x: bubble.midX, y: bubble.midY)), label(outgoing))
            XCTAssertTrue(menu.items.map(\.title).starts(with: ["React"]), "\(menu.items.map(\.title))")
            XCTAssertTrue(menu.items.contains { $0.title == "Reply" }, "\(menu.items.map(\.title))")
            let gutterX = outgoing ? bubble.minX - 20 : bubble.maxX + 20
            XCTAssertNil(cell.menu(at: NSPoint(x: gutterX, y: bubble.midY)), "the gutter: \(label(outgoing))")
            XCTAssertNil(cell.menu(at: NSPoint(x: outgoing ? side / 2 : width - side / 2, y: bubble.midY)), "the row's far edge: \(label(outgoing))")
        }
    }

    // A footer-led bubble is as wide as what its footer draws, the star's slot reserved at its leading edge.
    func testAFooterLedBubbleIsAsWideAsItsFooter() throws {
        for outgoing in [true, false] {
            let cell = cell(message(body: "k", outgoing: outgoing, starred: true))
            let placement = try footerPlacement(cell)
            XCTAssertEqual(try XCTUnwrap(placement.star).minX, 0, accuracy: 0.5, label(outgoing))
        }
    }

    // As on the iPhone: wrapped at the cap, the bubble shrinks to its widest line and the lines stay as they broke.
    func testWrappedTextShrinksToItsWidestLine() throws {
        let texts = [
            "https://open.spotify.com/track/3lPu0O9diHKNpumMWlQPNa?si=_BlfZj99SeytClIPNpTXOw",
            "The ferry leaves at ten from the north pier, so if we meet at half nine by the café we will have time for coffee.",
            "Spaces at the wrap stay put:" + String(repeating: " ", count: 200) + "and the next line follows them.",
        ]
        for (index, text) in texts.enumerated() {
            let wide = capContent(1_000)
            let layout = record(message("t\(index)", body: text, outgoing: false), width: 1_000)
            let textFrame = try XCTUnwrap(layout.textFrame)
            let atCap = measurer().measureText(input(message(body: text, outgoing: false)).text, width: wide)
            XCTAssertGreaterThan(atCap.height, 20, "wraps: \(text)")
            XCTAssertEqual(textFrame.height, atCap.height, "the same lines: \(text)")
            if index < 2 {
                XCTAssertLessThan(layout.key.contentWidth, wide - (index == 0 ? 100 : 0), "narrower than the cap: \(text)")
                XCTAssertEqual(layout.key.contentWidth, atCap.width, accuracy: 1, "the widest line at the cap: \(text)")
            }
            let cell = cell(message("t\(index)", body: text, outgoing: false), width: 1_000)
            let manager = try XCTUnwrap(cell.textView.layoutManager), container = try XCTUnwrap(cell.textView.textContainer)
            manager.ensureLayout(for: container)
            XCTAssertEqual(ceil(manager.usedRect(for: container).height), textFrame.height, "the cell lays it out alike: \(text)")
        }
    }

    // A quote wider than the reply's widest line lays the reply out between that line and the cap: the lines stay as
    // they broke at the cap, in the record and in the cell.
    func testAWrappedReplyWidenedByItsQuoteKeepsItsLines() throws {
        let word = String(repeating: "m", count: 18)
        var reply = message(body: Array(repeating: word, count: 3).joined(separator: " "), outgoing: true)
        reply.reply = TimelineReply(author: "Alex", body: String(repeating: "A long quoted message. ", count: 8))
        let wordWidth = measurer().measureText(input(message(body: word, outgoing: true)).text, width: nil).width
        let table = ceil((1.5 * wordWidth + 2 * MacTimelineMetrics.bubblePaddingH) / 0.84) + 2 * side
        let atCap = measurer().measureText(input(reply).text, width: capContent(table))
        let layout = record(reply, width: table)
        XCTAssertGreaterThan(layout.key.contentWidth, atCap.width + 1, "the quote widens it past its widest line")
        XCTAssertLessThan(layout.key.contentWidth, capContent(table), "and stays inside the cap")
        let textFrame = try XCTUnwrap(layout.textFrame)
        XCTAssertEqual(textFrame.height, atCap.height)
        let text = cell(reply, width: table).textView
        let manager = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
        manager.ensureLayout(for: container)
        XCTAssertEqual(ceil(manager.usedRect(for: container).height), textFrame.height)
    }

    func testABubbleIsAtLeast44PointsWide() {
        XCTAssertEqual(record(message(body: "k", outgoing: false, timed: false), width: width).bubbleFrame.width, 44)
    }

    func testRightToLeftTextHasItsNaturalWidth() {
        let hebrew = input(message(body: "שלום, מה שלומך היום?\nאני בסדר גמור, תודה רבה", outgoing: false)).text
        let natural = measurer().measureText(hebrew, width: nil).width
        XCTAssertEqual(natural, measurer().measureText(hebrew, width: 100_000).width, accuracy: 1)
        XCTAssertGreaterThan(natural, 100)
        XCTAssertLessThan(natural, 400)
    }

    // A left-to-right line beside a right-to-left one: the bubble takes the wider line, and both draw inside the text.
    func testMixedDirectionTextTakesItsWidestLine() throws {
        let mixed = message(body: "Hello\nשלום", outgoing: false, timed: false)
        XCTAssertLessThan(record(mixed, width: 1_000).key.contentWidth, 60)
        let text = cell(mixed, width: 1_000).textView
        let manager = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
        manager.ensureLayout(for: container)
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { _, used, _, _, _ in
            XCTAssertTrue(text.bounds.insetBy(dx: -0.5, dy: -0.5).contains(used), "\(used) in \(text.bounds)")
        }
    }

    // The quote's own width stops at 230 pt, as on the iPhone; a file chip's bubble is 240 pt whatever its name.
    func testALongQuoteOrFileNameNeverWidensTheBubble() {
        var reply = message(body: "ok", outgoing: true)
        reply.reply = TimelineReply(author: "Alex", body: String(repeating: "A long quoted message that goes on and on. ", count: 6))
        let quoteLimit = 230 + 8 + 2 * MacTimelineMetrics.bubblePaddingH
        XCTAssertLessThanOrEqual(record(reply, width: 1_000).bubbleFrame.width, quoteLimit)
        var longer = message(body: String(repeating: "A reply longer than its quote. ", count: 3), outgoing: true)
        longer.reply = reply.reply
        XCTAssertGreaterThan(record(longer, width: 1_000).bubbleFrame.width, quoteLimit + 100, "the reply's own text widens it")
        for name in ["a.pdf", String(repeating: "quarterly-report-final-", count: 4) + ".pdf"] {
            var file = message(body: "", outgoing: false)
            file.attachment = TimelineAttachment(name: name, mediaType: "application/pdf", size: 1_000, width: nil, height: nil)
            XCTAssertEqual(record(file, width: 1_000).bubbleFrame.width, 240, name)
        }
    }

    // One preview width for photos and link cards, within the cap in the narrowest pane, the photo's height following it
    // and the photo filling the bubble edge to edge.
    func testLinkCardsAndPhotosShareOneWidthWithinTheCap() throws {
        var link = message("l", body: "Coffee? https://example.org/cafe", outgoing: false)
        link.linkPreview = TimelineLinkPreview(url: try XCTUnwrap(URL(string: "https://example.org/cafe")), host: "example.org",
                                               title: "The Boathouse Café, on the water since the old ferry days", summary: "Coffee and buns.", variant: .small)
        var photo = message("p", body: "", outgoing: false)
        photo.attachment = TimelineAttachment(name: "p.jpg", mediaType: "image/jpeg", size: 1_000, width: 400, height: 300)
        for width in [1_000, 320] as [CGFloat] {
            let card = record(link, width: width), picture = record(photo, width: width)
            let cap = MacTimelineMetrics.cap(contentWidth: width - 2 * side)
            XCTAssertEqual(card.bubbleFrame.width, picture.bubbleFrame.width, "at \(width)")
            XCTAssertEqual(picture.bubbleFrame.width, min(280, cap), "at \(width)")
            XCTAssertEqual(picture.key.contentWidth + 2 * MacMediaPreview.edge, picture.bubbleFrame.width, "edge to edge at \(width)")
            let shown = MacMediaPreview.height(for: try XCTUnwrap(photo.attachment), width: picture.bubbleFrame.width)
            XCTAssertEqual(try XCTUnwrap(picture.extrasFrame), picture.bubbleFrame, "at \(width)")
            XCTAssertEqual(picture.bubbleFrame.height, shown, "at \(width)")
        }
    }

    // Reactions folded and an author clipped in a narrow pane show whole once it widens, though the bubble's width stays;
    // a row the width does not bind keeps its record.
    func testWideningUnfoldsReactionsAndAuthorsFittedToANarrowPane() throws {
        let reactions = ["❤️", "👍", "😂", "😮", "😢", "🙏", "🎉", "🔥", "👀", "💯"].map { TimelineReaction(emoji: $0, count: 1, isSelected: false) }
        let measurer = measurer()
        let reacted = input(message(outgoing: false, reactions: reactions))
        let narrow = measurer.layout(reacted, tableWidth: 300)
        let wide = measurer.layout(reacted, tableWidth: width, previous: narrow)
        XCTAssertEqual(wide.key.contentWidth, narrow.key.contentWidth)
        XCTAssertTrue(narrow.pills.contains { $0.emoji == nil }, "folded")
        XCTAssertFalse(wide.pills.contains { $0.emoji == nil }, "unfolded")
        XCTAssertEqual(measurer.layout(reacted, tableWidth: 301, previous: narrow).key, narrow.key, "the same pills: the record holds")
        var named = message("a", outgoing: false)
        named.author = String(repeating: "Averyverylongname ", count: 8)
        let group = MacBubbleTextBuilder.input(TimelineRow(message: named, dateHeader: nil, startsRun: true, endsRun: true), revision: 0,
                                               isGroup: true, accent: context.accent, body: MacTimelineMetrics.shared.body)
        let clipped = measurer.layout(group, tableWidth: 300)
        XCTAssertEqual(try XCTUnwrap(clipped.authorFrame).width, 300 - 2 * side - 12, "clipped to the pane")
        XCTAssertGreaterThan(try XCTUnwrap(measurer.layout(group, tableWidth: 1_000, previous: clipped).authorFrame).width, 300, "whole once widened")
        XCTAssertEqual(measurer.layout(group, tableWidth: 1).authorFrame?.width, 1, "clipped before the pane has a width")
        let bare = input(message("b", outgoing: false))
        XCTAssertEqual(measurer.layout(bare, tableWidth: 1_000, previous: measurer.layout(bare, tableWidth: width)).key,
                       measurer.layout(bare, tableWidth: width).key)
    }

    func testTheUnreadDividerStandsBetweenTheDayAndTheBubble() throws {
        let row = TimelineRow(message: message(outgoing: false), dateHeader: "Today", startsRun: true, endsRun: true, showsUnreadDivider: true)
        let input = MacBubbleTextBuilder.input(row, revision: 0, isGroup: false, accent: context.accent, body: MacTimelineMetrics.shared.body)
        let layout = measurer().layout(input, tableWidth: width)
        let cell = MacTimelineMessageCell(drawsWhole: layout.drawsWhole, context: context)
        cell.frame = CGRect(x: 0, y: 0, width: width, height: layout.height)
        cell.configure(layout, message: row.message)
        cell.layoutSubtreeIfNeeded()
        let divider = try part(MacUnreadDividerView.self, of: cell)
        XCTAssertGreaterThan(divider.frame.minY, try part(MacDayHeaderView.self, of: cell).frame.maxY)
        XCTAssertLessThan(divider.frame.maxY, cell.bubble.frame.minY)
        XCTAssertEqual(divider.frame.midX, cell.bounds.midX, accuracy: 0.5)
        let headings = cell.accessibilityChildren()?.compactMap { $0 as? MacTimelineHeadingElement } ?? []
        XCTAssertEqual(headings.map { $0.accessibilityLabel() }, ["Today", "Unread Messages"])
        XCTAssertFalse(cell.ownsReplySwipe(at: CGPoint(x: 20, y: divider.frame.midY)), "a swipe starts on the message")
    }

    // A jump's highlight pads the message (author line, bubble and pills) by the same amount above and below, leaves the
    // day header out and meets the neighbouring bubbles without covering them, wherever the message sits in its run.
    func testTheJumpHighlightPadsTheMessageEquallyAndLeavesTheDayHeaderOut() throws {
        func received(_ id: String, reactions: [TimelineReaction] = []) -> TimelineMessage {
            var message = message(id, outgoing: false, reactions: reactions)
            message.author = "alex@example.org"
            return message
        }
        let rows = [
            TimelineRow(message: received("first"), dateHeader: "Today", startsRun: true, endsRun: false),
            TimelineRow(message: received("middle"), dateHeader: nil, startsRun: false, endsRun: false),
            TimelineRow(message: received("reacted", reactions: [TimelineReaction(emoji: "👍", count: 2, isSelected: false)]),
                        dateHeader: nil, startsRun: false, endsRun: true),
            TimelineRow(message: message("own", outgoing: true), dateHeader: nil, startsRun: true, endsRun: false),
            TimelineRow(message: message("own-last", outgoing: true), dateHeader: nil, startsRun: false, endsRun: true),
        ]
        var rowTop: CGFloat = 0
        var placed: [(id: String, band: CGRect, bubble: CGRect)] = []
        for row in rows {
            let input = MacBubbleTextBuilder.input(row, revision: 0, isGroup: true, accent: context.accent, body: MacTimelineMetrics.shared.body)
            let layout = measurer().layout(input, tableWidth: width)
            let cell = MacTimelineMessageCell(drawsWhole: layout.drawsWhole, context: context)
            cell.frame = CGRect(x: 0, y: 0, width: width, height: layout.height)
            cell.configure(layout, message: row.message)
            cell.layoutSubtreeIfNeeded()
            let id = row.message.id
            let band = try part(MacRowTintView.self, of: cell).frame
            let content = cell.messageFrame
            XCTAssertEqual(band.minX, 0, "edge to edge: \(id)")
            XCTAssertEqual(band.width, cell.bounds.width, "edge to edge: \(id)")
            XCTAssertGreaterThan(content.minY - band.minY, 0, id)
            XCTAssertEqual(content.minY - band.minY, band.maxY - content.maxY, accuracy: 0.01, "equal padding: \(id)")
            if row.dateHeader != nil {
                XCTAssertGreaterThanOrEqual(band.minY, try part(MacDayHeaderView.self, of: cell).frame.maxY, "below the day header: \(id)")
            }
            placed.append((id, band.offsetBy(dx: 0, dy: rowTop), cell.bubbleFrame.offsetBy(dx: 0, dy: rowTop)))
            rowTop += layout.height
        }
        for (above, below) in zip(placed, placed.dropFirst()) {
            XCTAssertLessThanOrEqual(above.band.maxY, below.bubble.minY + 0.01, "\(above.id) leaves \(below.id) uncovered")
            XCTAssertGreaterThanOrEqual(below.band.minY, above.bubble.maxY - 0.01, "\(below.id) leaves \(above.id) uncovered")
        }
    }
}

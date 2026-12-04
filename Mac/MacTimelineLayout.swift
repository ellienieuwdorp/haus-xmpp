import AppKit
import CoreText
import SwiftUI
import XMPPProtocol

// Row records are keyed by id, revision and content width (and the width that clips an author or folds reactions), so
// widths giving one content width (a bubble's own, or from about 699 pt the 560 pt cap) reuse them. Records are made on
// a serial queue and, for rows in sight, on the main thread; the cell mirrors them for sent messages.

// Fonts are immutable, so the measuring queue may read them.
struct MacTimelineMetrics: @unchecked Sendable {
    let body: NSFont
    let captionSemibold: NSFont
    let footnote: NSFont
    let caption2: NSFont
    let caption2Semibold: NSFont
    let pillEmoji: NSFont
    let captionLine: CGFloat
    let footnoteLine: CGFloat
    let caption2Line: CGFloat
    let pillEmojiLine: CGFloat
    let starSize: CGSize
    let star: NSImage

    @MainActor static let shared = MacTimelineMetrics()

    @MainActor private init() {
        body = NSFont.preferredFont(forTextStyle: .body)
        let caption = NSFont.preferredFont(forTextStyle: .caption1)
        captionSemibold = NSFont.systemFont(ofSize: caption.pointSize, weight: .semibold)
        footnote = NSFont.preferredFont(forTextStyle: .footnote)
        caption2 = NSFont.preferredFont(forTextStyle: .caption2)
        caption2Semibold = NSFont.systemFont(ofSize: caption2.pointSize, weight: .semibold)
        pillEmoji = NSFont.systemFont(ofSize: 12)
        let layout = NSLayoutManager()
        captionLine = ceil(layout.defaultLineHeight(for: caption))
        footnoteLine = ceil(layout.defaultLineHeight(for: footnote))
        caption2Line = ceil(layout.defaultLineHeight(for: caption2))
        pillEmojiLine = ceil(layout.defaultLineHeight(for: pillEmoji))
        let configuration = NSImage.SymbolConfiguration(pointSize: caption2.pointSize, weight: .regular, scale: .small)
        star = NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)?.withSymbolConfiguration(configuration) ?? NSImage()
        star.isTemplate = true
        starSize = CGSize(width: ceil(star.size.width), height: ceil(star.size.height))
    }

    static let sidePadding: CGFloat = 16
    static let bubblePaddingH: CGFloat = 12
    static let bubbleTop: CGFloat = 8
    static let bubbleBottom: CGFloat = 6
    static let partSpacing: CGFloat = 4
    static let stackSpacing: CGFloat = 2
    static let cornerRadius: CGFloat = 16
    static let pillPaddingH: CGFloat = 7
    // The emoji's line with 2.5 pt clear above and below it: 20 pt for the 12 pt emoji.
    var pillHeight: CGFloat { pillEmojiLine + 5 }
    // The time, star and receipt row.
    var footerHeight: CGFloat { max(caption2Line, Self.statusSlot.height, starSize.height) }
    static let statusScale = MessageStatusArt.bubbleHeight / MessageStatusArt.designHeight
    static let statusSlot = CGSize(width: MessageStatusArt.slotWidth * statusScale, height: MessageStatusArt.bubbleHeight)
    // Photos, videos and link cards share one 280 pt bubble, as on the iPhone, so a card never follows its caption.
    static let previewContentWidth = MacMediaPreview.widest - 2 * MacMediaPreview.edge
    static let minimumContentWidth: CGFloat = 44 - 2 * bubblePaddingH
    static let fileChipContentWidth: CGFloat = 240 - 2 * bubblePaddingH

    static func cap(contentWidth width: CGFloat) -> CGFloat { floor(max(120, min(560, width * 0.84, width - 32))) }

    // Core Text, so the measuring queue may call it; the footer and the pills draw at the widths it gives.
    static func lineWidth(_ string: String, _ font: NSFont) -> CGFloat {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font]))
        return ceil(CTLineGetTypographicBounds(line, nil, nil, nil))
    }
}

// An immutable snapshot the measuring queue may read.
struct MacRowInput: @unchecked Sendable {
    let id: String
    let revision: Int
    let text: NSAttributedString
    let header: String?
    let showsUnreadDivider: Bool
    let author: String?
    let isOutgoing: Bool
    let footer: String?
    let hasStatus: Bool
    let reactions: [(emoji: String, count: String?)]
    let startsRun: Bool
    let extras: Extras?
    let row: TimelineRow
    let furtherTiles: [MacRowInput]
    var message: TimelineMessage { row.message }

    struct Extras: Sendable {
        let content: MacExtrasSizes.Content
        let fixedWidth: CGFloat?
        // Everything but a photo's or video's preview, whose height follows the width it is shown at.
        let estimateBesideMedia: CGFloat

        func estimate(contentWidth: CGFloat) -> CGFloat {
            guard let attachment = content.attachment, attachment.showsPreview else { return estimateBesideMedia }
            return estimateBesideMedia + MacMediaPreview.height(for: attachment, width: contentWidth + 2 * MacMediaPreview.edge)
                - (content.reply == nil ? MacMediaPreview.top : 0)
        }
    }

    var hasText: Bool { text.length > 0 }
}

// In the cell's flipped coordinates, for a bubble on the leading side.
struct MacRowLayout: @unchecked Sendable {
    struct Key: Hashable {
        let id: String
        let revision: Int
        let contentWidth: CGFloat
        // The width the author's name is clipped to; nil when it shows whole.
        var authorLimit: CGFloat?
        // How many reaction pills show before the "+N" pill; nil when all of them do.
        var shownPills: Int?
    }

    let key: Key
    let input: MacRowInput
    var height: CGFloat
    let headings: MacRowHeadings
    let authorFrame: CGRect?
    let bubbleFrame: CGRect
    // Spans from the bubble's top edge, so a photo can reach into the bubble's padding.
    let extrasFrame: CGRect?
    let textFrame: CGRect?
    // Over a captionless photo or video it takes in the scrim's padding round the time row.
    let footerFrame: CGRect
    let reactionsFrame: CGRect?
    let pills: [MacReactionPill]
    let drawsWhole: Bool
    // Made off the main thread before SwiftUI measured the extras: their height is a guess, measured again when shown.
    let provisional: Bool
    var isStandIn = false
    var tile: MacAlbumTile?
    var furtherTiles: [MacRowLayout] = []
}

extension MacRowLayout {
    func settled(_ input: MacRowInput, extrasHeight delta: CGFloat) -> MacRowLayout {
        func moved(_ rect: CGRect?) -> CGRect? { rect?.offsetBy(dx: 0, dy: delta) }
        var bubble = bubbleFrame
        bubble.size.height += delta
        var extras = extrasFrame
        extras?.size.height += delta
        return MacRowLayout(key: key, input: input, height: height + delta, headings: headings, authorFrame: authorFrame, bubbleFrame: bubble,
                            extrasFrame: extras, textFrame: moved(textFrame), footerFrame: footerFrame.offsetBy(dx: 0, dy: delta),
                            reactionsFrame: moved(reactionsFrame), pills: pills, drawsWhole: drawsWhole, provisional: false)
    }

    // Shown until the table takes the record's own height: what falls below the row's edge is cropped.
    func standIn(height: CGFloat) -> MacRowLayout {
        var copy = self
        (copy.height, copy.isStandIn) = (height, true)
        return copy
    }
}

struct MacReactionPill: Equatable, Sendable {
    let emoji: String?
    let count: String?
    let width: CGFloat
}

// One per table, as its revisions are, shared by its two measurers so the main thread finds what the queue measured.
final class MacNaturalWidths: @unchecked Sendable {
    struct Widths {
        let footer: CGFloat
        let author: CGFloat
        let pills: [CGFloat]
    }

    // The text laid out at `width`: its widest line and its height. Greedy line breaking breaks the same lines at any
    // width from `widest` to `width`, so the wrap answers for all of them.
    struct Wrap {
        let width: CGFloat
        let widest: CGFloat
        let height: CGFloat

        func holds(_ width: CGFloat) -> Bool { widest <= width && width <= self.width }
    }

    private struct Entry {
        let revision: Int
        let widths: Widths
        // Measured only for a row that may take its text's width, never for one with a fixed preview width.
        var unwrapped: Wrap?
        // The last few caps' wraps, so a resize back and forth measures nothing.
        var wraps: [Wrap] = []
    }

    private static let keptWraps = 3
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func widths(_ id: String, revision: Int) -> Widths? {
        lock.withLock { entries[id].flatMap { $0.revision == revision ? $0.widths : nil } }
    }

    func store(_ id: String, revision: Int, widths: Widths) {
        lock.withLock { entries[id] = Entry(revision: revision, widths: widths) }
    }

    func unwrapped(_ id: String, revision: Int) -> Wrap? {
        lock.withLock { entries[id].flatMap { $0.revision == revision ? $0.unwrapped : nil } }
    }

    // A wrap whose lines are those at `width`.
    func wrap(_ id: String, revision: Int, holding width: CGFloat) -> Wrap? {
        lock.withLock {
            guard let entry = entries[id], entry.revision == revision else { return nil }
            if let unwrapped = entry.unwrapped, unwrapped.holds(width) { return unwrapped }
            return entry.wraps.last { $0.holds(width) }
        }
    }

    func store(_ id: String, revision: Int, unwrapped: Wrap) {
        lock.withLock { if entries[id]?.revision == revision { entries[id]?.unwrapped = unwrapped } }
    }

    func store(_ id: String, revision: Int, wrap: Wrap) {
        lock.withLock {
            guard var entry = entries[id], entry.revision == revision else { return }
            entry.wraps = Array((entry.wraps + [wrap]).suffix(Self.keptWraps))
            entries[id] = entry
        }
    }
}

// One measurer per thread. TextKit 1 may be used off the main thread with no view attached and one thread at a time,
// which the serial queue guarantees; it is configured as `BubbleTextView.TextStack`, so lines match to the point (Core
// Text differs by up to a hundred points on long texts).
final class MacRowMeasurer: @unchecked Sendable {
    let metrics: MacTimelineMetrics
    let queue = DispatchQueue(label: "haus.timeline.measure", qos: .utility)
    private let sizer: MacExtrasSizer?
    private let natural: MacNaturalWidths
    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer()

    init(metrics: MacTimelineMetrics, sizer: MacExtrasSizer?, natural: MacNaturalWidths) {
        self.metrics = metrics
        self.sizer = sizer
        self.natural = natural
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
    }

    // The widest line, not the union of the lines: a right-aligned line would stretch that to the container's edge.
    func measureText(_ text: NSAttributedString, width: CGFloat?) -> CGSize {
        let available = width ?? .greatestFiniteMagnitude
        storage.setAttributedString(text)
        container.size = NSSize(width: available, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        var widest: CGFloat = 0
        layoutManager.enumerateLineFragments(forGlyphRange: layoutManager.glyphRange(for: container)) { _, used, _, _, _ in
            widest = max(widest, used.width)
        }
        return CGSize(width: min(available, ceil(widest)), height: ceil(layoutManager.usedRect(for: container).height))
    }

    // `known` is false while the extras' width is a guess. As on the iPhone: text wider than the cap wraps there and
    // the bubble shrinks to its widest line; a bubble is at least 44 pt, one with a file chip 240 pt.
    func contentWidth(for input: MacRowInput, available: CGFloat) -> (width: CGFloat, known: Bool) {
        typealias M = MacTimelineMetrics
        let capContent = M.cap(contentWidth: available) - 2 * M.bubblePaddingH
        let widths = naturalWidths(input)
        if let fixed = input.fixedWidth { return (min(max(min(fixed, capContent), widths.footer), capContent), true) }
        let text = input.hasText ? textWidth(input, cap: capContent) : 0
        var natural = max(text, widths.footer, M.minimumContentWidth)
        var known = true
        if let extras = input.extras {
            if extras.content.attachment != nil { natural = max(natural, M.fileChipContentWidth) }
            if let ideal = extrasIdeal(input) { natural = max(natural, ideal) } else { known = false }
        }
        return (min(ceil(natural), capContent), known)
    }

    // The text's widest line once wrapped at `cap`. Laid out again at that narrower width TextKit must break the same
    // lines; if it did not, the text keeps the whole width.
    private func textWidth(_ input: MacRowInput, cap: CGFloat) -> CGFloat {
        if let wrap = natural.wrap(input.id, revision: input.revision, holding: cap) { return wrap.widest }
        if natural.unwrapped(input.id, revision: input.revision) == nil {
            let size = measureText(input.text, width: nil)
            let unwrapped = MacNaturalWidths.Wrap(width: .greatestFiniteMagnitude, widest: size.width, height: size.height)
            natural.store(input.id, revision: input.revision, unwrapped: unwrapped)
            if unwrapped.holds(cap) { return unwrapped.widest }
        }
        let wrapped = measureText(input.text, width: cap)
        var widest = wrapped.width
        if widest < cap, measureText(input.text, width: widest).height != wrapped.height { widest = cap }
        natural.store(input.id, revision: input.revision, wrap: MacNaturalWidths.Wrap(width: cap, widest: widest, height: wrapped.height))
        return widest
    }

    private func textHeight(_ input: MacRowInput, width: CGFloat) -> CGFloat {
        natural.wrap(input.id, revision: input.revision, holding: width)?.height ?? measureText(input.text, width: width).height
    }

    private func extrasIdeal(_ input: MacRowInput) -> CGFloat? {
        guard let content = input.extras?.content else { return nil }
        if let sizer { return MainActor.assumeIsolated { sizer.ideal(input.message, content: content) } }
        return MacExtrasSizes.shared.ideal(input.id, content: content)
    }

    private func extrasHeight(_ input: MacRowInput, width: CGFloat) -> CGFloat? {
        guard let content = input.extras?.content else { return nil }
        if let sizer { return MainActor.assumeIsolated { sizer.height(input.message, content: content, width: width) } }
        return MacExtrasSizes.shared.height(input.id, content: content, width: width)
    }

    func naturalWidths(_ input: MacRowInput) -> MacNaturalWidths.Widths {
        if let cached = natural.widths(input.id, revision: input.revision) { return cached }
        let widths = MacNaturalWidths.Widths(
            footer: footerWidth(input),
            author: input.startsRun ? input.author.map { MacTimelineMetrics.lineWidth($0, metrics.captionSemibold) } ?? 0 : 0,
            pills: input.reactions.map { pill($0.emoji, $0.count).width })
        natural.store(input.id, revision: input.revision, widths: widths)
        return widths
    }

    // The star's slot is there on every message, so starring never widens the bubble. Laid out as
    // `MacFooterView.placement` places it: the star from the leading edge, then the time and the receipt 4 pt apart.
    private func footerWidth(_ input: MacRowInput) -> CGFloat {
        var width = metrics.starSize.width
        if let footer = input.footer { width += 4 + MacTimelineMetrics.lineWidth(footer, metrics.caption2) }
        if input.hasStatus { width += 4 + MacTimelineMetrics.statusSlot.width }
        return width
    }

    // The available width binds only a row whose author name it clips or whose reactions it folds; every other row
    // keeps its record across widths giving the same content width.
    private func key(_ input: MacRowInput, available: CGFloat, contentWidth: CGFloat) -> MacRowLayout.Key {
        let widths = naturalWidths(input)
        // At least a point of room, so a pane laid out before it has a width still clips and folds.
        let authorRoom = max(1, available - 12), pillRoom = max(1, available - 20)
        return MacRowLayout.Key(id: input.id, revision: input.revision, contentWidth: contentWidth,
                                authorLimit: widths.author > authorRoom ? authorRoom : nil, shownPills: shownPills(widths.pills, room: pillRoom))
    }

    // On the main thread the extras' measured height replaces a queue record's guess.
    func layout(_ input: MacRowInput, tableWidth: CGFloat, previous: MacRowLayout? = nil) -> MacRowLayout {
        typealias M = MacTimelineMetrics
        let available = max(1, tableWidth - 2 * M.sidePadding)
        let (contentWidth, widthKnown) = self.contentWidth(for: input, available: available)
        let key = key(input, available: available, contentWidth: contentWidth)
        if let previous, previous.key == key, !previous.isStandIn {
            guard previous.provisional, sizer != nil else { return previous }
            if let frame = previous.extrasFrame, let height = extrasHeight(input, width: contentWidth) {
                return previous.settled(input, extrasHeight: M.bubbleTop + height - frame.height)
            }
        }
        let bubbleWidth = contentWidth + 2 * M.bubblePaddingH
        let footerHeight = metrics.footerHeight

        let headings = MacRowHeadings(input, metrics: metrics)
        var y = headings.bottom
        var authorFrame: CGRect?
        if input.startsRun, input.author != nil {
            let width = key.authorLimit ?? naturalWidths(input).author
            authorFrame = CGRect(x: M.sidePadding + 12, y: y, width: width, height: metrics.captionLine)
            y += metrics.captionLine + M.stackSpacing
        }
        let bubbleX = M.sidePadding
        let bubbleTop = y
        var inner = bubbleTop + M.bubbleTop
        var provisional = false
        var extrasFrame: CGRect?
        if let extras = input.extras {
            let measured = widthKnown ? extrasHeight(input, width: contentWidth) : nil
            if measured == nil { provisional = true }
            let height = measured ?? extras.estimate(contentWidth: contentWidth)
            extrasFrame = CGRect(x: bubbleX, y: bubbleTop, width: bubbleWidth, height: M.bubbleTop + height)
            // A caption under edge-to-edge media keeps the bubble's top padding from it.
            inner += height + (extras.endsWithMedia ? M.bubbleTop : M.partSpacing)
        }
        var textFrame: CGRect?
        if input.hasText {
            let height = textHeight(input, width: contentWidth)
            textFrame = CGRect(x: bubbleX + M.bubblePaddingH, y: inner, width: contentWidth, height: height)
            // TextKit adds the font's leading below the last line; the footer moves up into it, so a font that carries
            // leading sits as close to the time row as one that does not.
            inner += height - max(0, metrics.body.leading) + M.partSpacing
        }
        let (bubbleFrame, footerFrame) = MacFooterView.frames(input, bubble: CGRect(x: bubbleX, y: bubbleTop, width: bubbleWidth, height: 0),
                                                              extras: extrasFrame, footerTop: inner, footerHeight: footerHeight)
        y = bubbleFrame.maxY
        var reactionsFrame: CGRect?
        var pills: [MacReactionPill] = []
        if !input.reactions.isEmpty {
            pills = self.pills(input, shown: key.shownPills)
            let width = rowWidth(pills)
            let height = metrics.pillHeight
            // Into the bubble's 6 pt bottom padding only, clear of the footer (and over media, of its scrim), with 6 pt
            // kept below so the pills stay clear of the next message.
            y -= 3
            reactionsFrame = CGRect(x: M.sidePadding + 10, y: y, width: width, height: height)
            y += height + 6
        }
        let drawsWhole = input.text.length <= 1_000 && input.text.string.unicodeScalars.lazy.filter(CharacterSet.newlines.contains).count <= 40
            || measureText(input.text, width: BubbleTextView.narrowestText).height <= 4_000
        return arrangingAlbum(MacRowLayout(key: key, input: input, height: ceil(y), headings: headings, authorFrame: authorFrame, bubbleFrame: bubbleFrame,
                            extrasFrame: extrasFrame, textFrame: textFrame, footerFrame: footerFrame, reactionsFrame: reactionsFrame, pills: pills,
                            drawsWhole: drawsWhole, provisional: provisional))
    }

    private func pill(_ emoji: String?, _ count: String?) -> MacReactionPill {
        var width = 2 * MacTimelineMetrics.pillPaddingH
        if let emoji { width += MacTimelineMetrics.lineWidth(emoji, metrics.pillEmoji) }
        if let count { width += (emoji == nil ? 0 : 2) + MacTimelineMetrics.lineWidth(count, metrics.caption2Semibold) }
        return MacReactionPill(emoji: emoji, count: count, width: width)
    }

    func rowWidth(_ pills: [MacReactionPill]) -> CGFloat { rowWidth(pills.map(\.width)) }

    private func rowWidth(_ widths: [CGFloat]) -> CGFloat { widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * 4 }

    func pills(_ input: MacRowInput, shown: Int?) -> [MacReactionPill] {
        let shown = shown ?? input.reactions.count
        let pills = zip(input.reactions.prefix(shown), naturalWidths(input).pills).map { MacReactionPill(emoji: $0.emoji, count: $0.count, width: $1) }
        return shown < input.reactions.count ? pills + [pill(nil, "+\(input.reactions.count - shown)")] : pills
    }

    // Pills that do not fit fold into one "+N" pill; at least one shows.
    func shownPills(_ widths: [CGFloat], room: CGFloat) -> Int? {
        guard widths.count > 1, rowWidth(widths) > room else { return nil }
        return (1..<widths.count).last { shown in
            rowWidth(Array(widths.prefix(shown)) + [pill(nil, "+\(widths.count - shown)").width]) <= room
        } ?? 1
    }
}

// Safe off the main thread: rows past the first screenful are built on the measuring queue (link detection and date
// formatting are most of a reload).
enum MacBubbleTextBuilder {
    static func attributed(_ message: TimelineMessage, accent: AccentTheme, body: NSFont) -> NSAttributedString {
        guard !message.displayedText.isEmpty else { return NSAttributedString() }
        let font = message.showsPlaceholder ? NSFont(descriptor: body.fontDescriptor.withSymbolicTraits(.italic), size: 0) ?? body : body
        let color: NSColor = switch (message.isOutgoing, message.showsPlaceholder) {
        case (true, false): accent.bubbleText
        case (true, true): accent.bubbleText.withAlphaComponent(0.85)
        case (false, false): .labelColor
        case (false, true): .secondaryLabelColor
        }
        let text = NSMutableAttributedString(string: message.displayedText, attributes: [.font: font, .foregroundColor: color])
        for link in message.links where NSMaxRange(link.range) <= text.length {
            text.addAttribute(.link, value: link.url, range: link.range)
        }
        return NSAttributedString(attributedString: text)
    }

    static func input(_ row: TimelineRow, revision: Int, isGroup: Bool, accent: AccentTheme, body: NSFont) -> MacRowInput {
        let message = row.message
        return MacRowInput(id: message.id, revision: revision, text: attributed(message, accent: accent, body: body), header: row.dateHeader,
                           showsUnreadDivider: row.showsUnreadDivider, author: isGroup ? message.author.map { ContactName.display(for: $0, title: nil) } : nil,
                           isOutgoing: message.isOutgoing, footer: row.footerText,
                           hasStatus: row.statusGlyph != nil,
                           reactions: message.reactions.map { ($0.emoji, $0.count > 1 ? "\($0.count)" : nil) }, startsRun: row.startsRun,
                           extras: extras(message), row: row,
                           furtherTiles: row.furtherTiles.map { input($0, revision: revision, isGroup: isGroup, accent: accent, body: body) })
    }

    // A row's height before it is measured. A caption beside a photo, a video or a link card wraps at the fixed preview
    // width.
    static func estimatedHeight(_ row: TimelineRow, tableWidth: CGFloat) -> CGFloat {
        let capWidth = max(96, MacTimelineMetrics.cap(contentWidth: max(1, tableWidth - 32)) - 24)
        let extras = extras(row.message)
        let textWidth = min(extras?.fixedWidth ?? capWidth, capWidth)
        let lines = max(1, ceil(CGFloat(row.message.body.count) * 7 / textWidth)) + CGFloat(row.message.body.filter(\.isNewline).count)
        let grid = row.album.map { $0.grid().frames(width: min(textWidth, MacTimelineMetrics.previewContentWidth) + 24) { _ in 0 } }
        let extrasHeight = grid?.last.map { $0.maxY - 8 } ?? extras?.estimate(contentWidth: textWidth) ?? 0
        // Over a captionless photo or video, the footer takes no room of its own.
        let belowExtras = MacRowInput.Extras.footerOverMedia(row.message) ? 0 : lines * 16 + 4 + 13 + 6 + (extras?.endsWithMedia == true ? 4 : 0)
        return 2 + MacRowHeadings.estimatedHeight(row) + (row.startsRun ? 8 : 0) + 8 + extrasHeight + belowExtras
            + (row.message.reactions.isEmpty ? 0 : 23)
    }

    static func extras(_ message: TimelineMessage) -> MacRowInput.Extras? {
        guard !message.showsPlaceholder, message.reply != nil || message.attachment != nil || message.linkPreview != nil else { return nil }
        var estimate: CGFloat = 0
        var parts = 0
        if message.reply != nil { estimate += 32; parts += 1 }
        if let attachment = message.attachment {
            if !attachment.showsPreview { estimate += 36 }
            parts += 1
        }
        if message.linkPreview != nil { estimate += 72; parts += 1 }
        estimate += CGFloat(max(0, parts - 1)) * MacTimelineMetrics.partSpacing
        let fixed = message.attachment?.showsPreview == true || message.linkPreview != nil
        return MacRowInput.Extras(content: MacExtrasSizes.Content(message), fixedWidth: fixed ? MacTimelineMetrics.previewContentWidth : nil,
                                  estimateBesideMedia: estimate)
    }
}

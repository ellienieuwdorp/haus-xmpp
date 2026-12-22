import AppKit

// What a row shows above its author and bubble: the day, then the unread divider.
struct MacRowHeadings: Sendable {
    private(set) var day: (width: CGFloat, y: CGFloat, height: CGFloat)?
    private(set) var unread: (y: CGFloat, height: CGFloat)?
    let bottom: CGFloat

    private static let spacing: CGFloat = 10

    init(bottom: CGFloat) { self.bottom = bottom }

    init(_ input: MacRowInput, metrics: MacTimelineMetrics) {
        guard input.header != nil || input.showsUnreadDivider else {
            bottom = input.startsRun ? 10 : 2
            return
        }
        var y = 2 + Self.spacing
        if let text = input.header {
            let height = metrics.captionLine + 8
            day = (MacTimelineMetrics.lineWidth(text, metrics.captionSemibold) + 20, y, height)
            y += height + Self.spacing + MacTimelineMetrics.stackSpacing
        }
        if input.showsUnreadDivider {
            unread = (y, metrics.footnoteLine)
            y += metrics.footnoteLine + Self.spacing + MacTimelineMetrics.stackSpacing
        }
        bottom = y
    }

    static func estimatedHeight(_ row: TimelineRow) -> CGFloat { (row.dateHeader == nil ? 0 : 46) + (row.showsUnreadDivider ? 25 : 0) }
}

@MainActor final class MacRowHeadingViews {
    private let day = MacDayHeaderView(), unread = MacUnreadDividerView()
    private let dayElement = MacTimelineHeadingElement(), unreadElement = MacTimelineHeadingElement()

    init() {
        dayElement.heading = day
        unreadElement.heading = unread
        unreadElement.setAccessibilityLabel(MacUnreadDividerView.text)
    }

    var views: [NSView] { [day, unread] }
    var accessibilityElements: [Any] { (day.isHidden ? [] : [dayElement]) + (unread.isHidden ? [] : [unreadElement]) }

    func contains(y: CGFloat) -> Bool { views.contains { !$0.isHidden && y < $0.frame.maxY } }

    func show(_ layout: MacRowLayout) {
        day.isHidden = layout.headings.day == nil
        day.text = layout.input.header ?? ""
        dayElement.setAccessibilityLabel(day.text)
        unread.isHidden = layout.headings.unread == nil
    }

    func place(_ headings: MacRowHeadings, rowWidth: CGFloat) {
        if let day = headings.day {
            self.day.frame = CGRect(x: floor((rowWidth - day.width) / 2), y: day.y, width: day.width, height: day.height)
        }
        if let unread = headings.unread {
            let side = MacTimelineMetrics.sidePadding
            self.unread.frame = CGRect(x: side, y: unread.y, width: max(0, rowWidth - 2 * side), height: unread.height)
        }
    }
}

final class MacDayHeaderView: MacTimelineDrawnView {
    var text = "" { didSet { if text != oldValue { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: MacTimelineMetrics.shared.captionSemibold, .foregroundColor: NSColor.secondaryLabelColor]
        (text as NSString).draw(at: NSPoint(x: 10, y: 4), withAttributes: attributes)
    }
}

final class MacUnreadDividerView: MacTimelineDrawnView {
    static let text = "Unread Messages"

    override func draw(_ dirtyRect: NSRect) {
        let font = MacTimelineMetrics.shared.footnote
        let width = MacTimelineMetrics.lineWidth(Self.text, font)
        let label = NSRect(x: floor((bounds.width - width) / 2), y: 0, width: width, height: bounds.height)
        (Self.text as NSString).draw(at: label.origin, withAttributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
        let hairline = 1 / (window?.backingScaleFactor ?? 2)
        let y = floor(bounds.midY), gap: CGFloat = 10
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: y, width: max(0, label.minX - gap), height: hairline).fill()
        NSRect(x: label.maxX + gap, y: y, width: max(0, bounds.width - label.maxX - gap), height: hairline).fill()
    }
}

final class MacTimelineHeadingElement: NSAccessibilityElement {
    weak var heading: NSView?

    override func accessibilityRole() -> NSAccessibility.Role? { NSAccessibility.Role(rawValue: "AXHeading") }

    override func accessibilityParent() -> Any? {
        let heading = heading
        return MainActor.assumeIsolated { heading?.superview }
    }

    override func accessibilityFrame() -> NSRect {
        let heading = heading
        return MainActor.assumeIsolated {
            guard let heading, let window = heading.window else { return .zero }
            return window.convertToScreen(heading.convert(heading.bounds, to: nil))
        }
    }
}

enum MacTimelineRotorLabel {
    static func label(for message: TimelineMessage, contactName: String?) -> String {
        let speaker = message.isOutgoing ? "You" : message.senderName(contactName: contactName) ?? "Contact"
        let content = message.displayedText.isEmpty ? message.attachment.map { "\($0.kindLabel) \($0.name)" } ?? "" : message.displayedText
        let time = message.sentAt?.formatted(date: .omitted, time: .shortened)
        return [content.isEmpty ? speaker : "\(speaker): \(content)", time].compactMap { $0 }.joined(separator: ", ")
    }
}

import AppKit

// What a row shows above its author and bubble: the day, then a divider.
struct MacRowHeadings: Sendable {
    private(set) var day: (width: CGFloat, y: CGFloat, height: CGFloat)?
    private(set) var divider: (y: CGFloat, height: CGFloat)?
    let bottom: CGFloat

    private static let spacing: CGFloat = 10

    init(bottom: CGFloat) { self.bottom = bottom }

    init(_ input: MacRowInput, metrics: MacTimelineMetrics) {
        guard input.header != nil || input.divider != nil else {
            bottom = input.startsRun ? 10 : 2
            return
        }
        var y = 2 + Self.spacing
        if let text = input.header {
            let height = metrics.captionLine + 8
            day = (MacTimelineMetrics.lineWidth(text, metrics.captionSemibold) + 20, y, height)
            y += height + Self.spacing + MacTimelineMetrics.stackSpacing
        }
        if input.divider != nil {
            divider = (y, metrics.footnoteLine)
            y += metrics.footnoteLine + Self.spacing + MacTimelineMetrics.stackSpacing
        }
        bottom = y
    }

    static func estimatedHeight(_ row: TimelineRow) -> CGFloat { (row.dateHeader == nil ? 0 : 46) + (row.divider == nil ? 0 : 25) }
}

@MainActor final class MacRowHeadingViews {
    private let day = MacDayHeaderView(), divider = MacDividerView()
    private let dayElement = MacTimelineHeadingElement(), dividerElement = MacTimelineHeadingElement()

    init() {
        dayElement.heading = day
        dividerElement.heading = divider
    }

    var views: [NSView] { [day, divider] }
    var accessibilityElements: [Any] { (day.isHidden ? [] : [dayElement]) + (divider.isHidden ? [] : [dividerElement]) }

    func contains(y: CGFloat) -> Bool { views.contains { !$0.isHidden && y < $0.frame.maxY } }

    func show(_ layout: MacRowLayout) {
        day.isHidden = layout.headings.day == nil
        day.text = layout.input.header ?? ""
        dayElement.setAccessibilityLabel(day.text)
        divider.isHidden = layout.headings.divider == nil
        divider.text = layout.input.divider ?? ""
        dividerElement.setAccessibilityLabel(divider.text)
    }

    func place(_ headings: MacRowHeadings, rowWidth: CGFloat) {
        if let day = headings.day {
            self.day.frame = CGRect(x: floor((rowWidth - day.width) / 2), y: day.y, width: day.width, height: day.height)
        }
        if let divider = headings.divider {
            let side = MacTimelineMetrics.sidePadding
            self.divider.frame = CGRect(x: side, y: divider.y, width: max(0, rowWidth - 2 * side), height: divider.height)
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

final class MacDividerView: MacTimelineDrawnView {
    var text = "" { didSet { if text != oldValue { needsDisplay = true } } }

    override func draw(_ dirtyRect: NSRect) {
        let font = MacTimelineMetrics.shared.footnote
        let width = MacTimelineMetrics.lineWidth(text, font)
        let label = NSRect(x: floor((bounds.width - width) / 2), y: 0, width: width, height: bounds.height)
        (text as NSString).draw(at: label.origin, withAttributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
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

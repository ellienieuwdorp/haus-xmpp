import AppKit

final class MacTimelineMessageElement: NSAccessibilityElement, NSAccessibilityElementProtocol {
    weak var cell: MacTimelineMessageCell?
    var message: TimelineMessage?

    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityParent() -> Any? { cell }
    override func accessibilityIdentifier() -> String { message.map { "message.\($0.id)" } ?? "" }

    override func accessibilityFrame() -> NSRect {
        let cell = cell
        return MainActor.assumeIsolated {
            guard let cell, let window = cell.window else { return .zero }
            return window.convertToScreen(cell.convert(cell.messageFrame, to: nil))
        }
    }

    // Read when asked, so it is current without the cell being configured again.
    override func accessibilityValue() -> Any? {
        let cell = cell, message = message
        let value: String? = MainActor.assumeIsolated {
            guard let message, message.isOutgoing, let fraction = cell?.context.uploads?.fractions[message.id] else { return nil }
            return "Uploading, \(UploadProgress.percent(fraction))"
        }
        return value
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let cell = cell
        // AppKit asks for accessibility on the main thread, where assumeIsolated runs the closure synchronously.
        nonisolated(unsafe) var actions: [NSAccessibilityCustomAction]?
        MainActor.assumeIsolated { actions = cell?.accessibilityActions() }
        return actions
    }

    override func accessibilityPerformShowMenu() -> Bool {
        let cell = cell, id = message?.id
        return MainActor.assumeIsolated {
            guard let cell, let id else { return false }
            cell.context.openMenu(id)
            return true
        }
    }
}

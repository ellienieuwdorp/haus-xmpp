import AppKit
import XMPPProtocol

enum MacTimelineKey: Equatable {
    case scroll(MacTimelineController.KeyScroll)
    case focus(forward: Bool)
    case escape
}

// What a click on a bubble does that its menu does not list, for a menu the keyboard opened.
@MainActor enum MacKeyboardMenuItems {
    static func add(to menu: NSMenu, message: TimelineMessage, openAttachment: @escaping () -> Void, openLink: @escaping (URL) -> Void,
                    showQuote: (() -> Void)?) {
        var items: [NSMenuItem] = []
        if let attachment = MessageActionMenu.attachmentAction(for: message) {
            items.append(MacMenuAction.item(attachment.title.capitalized, symbol: "eye", run: openAttachment))
        }
        for link in message.links {
            items.append(MacMenuAction.item(MessageActionMenu.linkAccessibilityTitle(for: link), symbol: "link") { openLink(link.url) })
        }
        if let showQuote { items.append(MacMenuAction.item(MacKeyboardMenuItems.showQuoteTitle, symbol: "text.quote", run: showQuote)) }
        guard !items.isEmpty else { return }
        menu.addItem(.separator())
        items.forEach(menu.addItem)
    }

    static let showQuoteTitle = MessageActionMenu.showQuoteTitle

    #if DEBUG
    static func titles(of menu: NSMenu) -> String {
        menu.items.map { item in
            if item.isSeparatorItem { return "|" }
            if let palette = item.submenu, palette.presentationStyle == .palette { return "[\(palette.items.count) reactions]" }
            return item.title + (item.isEnabled ? "" : " (off)")
        }
        .joined(separator: " ")
    }
    #endif
}

extension MacTimelineTableView {
    // The focused message speaks for the table, as its ring shows.
    override var accessibilityFocusedUIElement: Any? { timeline?.focusedElement ?? super.accessibilityFocusedUIElement }
}

extension MacTimelineTableController {
    fileprivate var focusedElement: MacTimelineMessageElement? {
        var found: MacTimelineMessageElement?
        table.enumerateAvailableRowViews { rowView, _ in
            guard let cell = rowView.view(atColumn: 0) as? MacTimelineMessageCell, cell.showsFocusRing else { return }
            found = cell.element
        }
        return found
    }

    // VoiceOver follows the keyboard's focus.
    func focusVoiceOver(on id: String) {
        guard NSWorkspace.shared.isVoiceOverEnabled, let element = element(for: id) else { return }
        takeKeyboardFocus()
        NSAccessibility.post(element: element, notification: .focusedUIElementChanged)
    }
}

extension TimelineMessage {
    func listed(asResult isResult: Bool) -> TimelineMessage {
        var message = self
        message.isResult = isResult
        return message
    }

    func senderName(contactName: String?) -> String? {
        author.map { ContactName.display(for: $0, title: nil) } ?? contactName
    }
}

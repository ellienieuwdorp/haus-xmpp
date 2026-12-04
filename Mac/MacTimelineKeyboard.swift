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
    // The focused message speaks for the table, with or without its ring.
    override var accessibilityFocusedUIElement: Any? { timeline?.focusedElement ?? super.accessibilityFocusedUIElement }
}

extension MacTimelineController {
    // A click leaves the ring off: the jump's highlight marks where it landed, and the next arrow key starts from there.
    var ringID: String? { focusedByKey ? focusedID : nil }

    // A choice in a menu the keyboard opened may not arrive as a key, so any other event leaves the ring as it was.
    var jumpsByKey: Bool {
        switch NSApp.currentEvent?.type {
        case .keyDown: true
        case .leftMouseDown, .leftMouseUp, .rightMouseUp: false
        default: focusedByKey
        }
    }

    func bubbleTextKey(_ key: MacTimelineKey, in id: String) {
        switch key {
        case .scroll(let move):
            scroll(move)
        case .focus(let forward):
            requestKeyboardFocus()
            moveFocus(forward: forward, from: id)
        case .escape:
            onEscape()
        }
    }
}

extension MacTimelineTableController {
    fileprivate var focusedElement: MacTimelineMessageElement? {
        guard view.window?.firstResponder === table, let id = timeline?.focusedID, let row = row(of: id) else { return nil }
        return (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? MacTimelineMessageCell)?.tile(showing: id).element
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

import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor struct MacComposerKeyActions {
    var send: () -> Void
    var editLast: () -> Bool
    var cancel: () -> Bool
    var attach: (MacComposerAttachments) -> Bool
    // Continuity Camera offers its items only while this is true.
    var canAttach: () -> Bool
    var focusPrevious: (() -> Void)? = nil
}

enum MacComposerAttachments {
    case files([URL])
    case image(Data, UTType)
    case pdf(Data)

    // File URLs win (Finder also puts the file's name as text and its icon as an image); text wins over an image
    // rendition of itself (Pages, Notes and browsers put both); an image without text is an image. nil pastes text.
    static func read(from pasteboard: NSPasteboard) -> MacComposerAttachments? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return .files(urls)
        }
        let types = pasteboard.types ?? []
        if types.contains(.string) || types.contains(.rtf) || types.contains(.html) { return nil }
        for (type, uti) in imageTypes where types.contains(type) {
            if let data = pasteboard.data(forType: type) { return .image(data, uti) }
        }
        if types.contains(.pdf), let data = pasteboard.data(forType: .pdf) { return .pdf(data) }
        return nil
    }

    // An animation comes with a still of itself.
    static let imageTypes: [(NSPasteboard.PasteboardType, UTType)] = [
        (NSPasteboard.PasteboardType(UTType.gif.identifier), .gif), (NSPasteboard.PasteboardType(UTType.webP.identifier), .webP),
        (.png, .png), (.tiff, .tiff), (NSPasteboard.PasteboardType(UTType.jpeg.identifier), .jpeg), (NSPasteboard.PasteboardType(UTType.heic.identifier), .heic),
    ]
    static let pasteboardTypes: [NSPasteboard.PasteboardType] = [.fileURL] + imageTypes.map(\.0) + [.pdf]
}

// The draft goes to `state` on every change and comes back only when the composer replaces it.
struct MacComposerTextField: NSViewRepresentable {
    @Bindable var state: MacComposerState
    let placeholder: String
    let actions: MacComposerKeyActions
    let focusRequests: Int

    static let font = NSFont.preferredFont(forTextStyle: .body)
    static let maxLines = 8
    static let oneLineHeight: CGFloat = 44
    static let lineHeight: CGFloat = NSLayoutManager().defaultLineHeight(for: font)
    // Makes one line exactly `oneLineHeight` tall, so the field fills the composer row it sits bottom-aligned in.
    static let verticalInset: CGFloat = ((oneLineHeight - lineHeight) / 2).rounded(.down)

    func makeCoordinator() -> Coordinator { Coordinator(state: state) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = MacComposerTextView(usingTextLayoutManager: true)
        textView.configure()
        textView.delegate = context.coordinator
        textView.actions = actions
        textView.string = state.draft
        context.coordinator.textView = textView
        context.coordinator.focusRequests = focusRequests
        state.textView = textView
        #if DEBUG
        MacComposerTour.textView = textView
        #endif
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? MacComposerTextView else { return }
        textView.actions = actions
        textView.setAccessibilityPlaceholderValue(placeholder)
        // The composer replaced the draft; typing never gets here with a different string. Never while an input method
        // composes: replacing the text would drop its marked text.
        let draft = state.draft
        if textView.string != draft, !textView.hasMarkedText() {
            textView.string = draft
            textView.setSelectedRange(NSRange(location: (draft as NSString).length, length: 0))
            // Undo must not reach back across a send into text that is no longer in the field.
            context.coordinator.undo.removeAllActions()
        }
        if context.coordinator.focusRequests != focusRequests {
            context.coordinator.focusRequests = focusRequests
            textView.focus()
        }
    }

    // Measured from the text alone: resizing the text view here would invalidate the layout SwiftUI is in.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView scrollView: NSScrollView, context: Context) -> CGSize? {
        let text = (scrollView.documentView as? NSTextView)?.string ?? state.draft
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? scrollView.frame.width
        let height = min(max(Self.textHeight(text, width: width), Self.lineHeight), Self.lineHeight * CGFloat(Self.maxLines))
        return CGSize(width: proposal.width ?? width, height: height + 2 * Self.verticalInset)
    }

    static func textHeight(_ text: String, width: CGFloat) -> CGFloat {
        guard !text.isEmpty, width > 0 else { return lineHeight }
        let bounds = NSAttributedString(string: text, attributes: [.font: font])
            .boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(bounds.height) + (text.last?.isNewline == true ? lineHeight : 0)
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let state: MacComposerState
        var focusRequests = 0
        // Not the window's: a draft's history stays with its chat, and a send clears it.
        let undo = UndoManager()
        weak var textView: MacComposerTextView?

        init(state: MacComposerState) {
            self.state = state
            super.init()
            // Undo and redo outside the Edit menu skip `textDidChange`; reading the text back keeps the draft current.
            for name in [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(undoChanged), name: name, object: undo)
            }
        }

        @objc private func undoChanged() {
            guard let textView, state.draft != textView.string else { return }
            state.draft = textView.string
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            state.draft = textView.string
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }
    }
}

final class MacComposerTextView: NSTextView {
    var actions: MacComposerKeyActions?
    private var keyEvent: NSEvent?

    func configure() {
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFindBar = false
        font = MacComposerTextField.font
        textColor = .labelColor
        drawsBackground = false
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = true
        textContainer?.lineFragmentPadding = 0
        textContainerInset = NSSize(width: 0, height: MacComposerTextField.verticalInset)
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        // Corrections, text replacement and smart punctuation follow the system settings, which a new text view reads.
        isContinuousSpellCheckingEnabled = true
        writingToolsBehavior = .complete
        setAccessibilityLabel("Message")
        setAccessibilityHelp("Return sends. Shift-Return starts a new line. Tab moves on.")
        setAccessibilityIdentifier("messageComposer")
    }

    func focus() {
        guard let window else { wantsFocus = true; return }
        wantsFocus = false
        if window.firstResponder !== self { window.makeFirstResponder(self) }
    }

    private var wantsFocus = true

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, wantsFocus else { return }
        // After SwiftUI has put the rest of the window's views in place, so nothing it adds later takes focus back.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window else { return }
            // A chat opened by arrowing through the chat list leaves the keys with the list, and one opened with its
            // window leaves them in a field already given them (Find Chat's search field).
            if window.firstResponder is NSTableView, NSApp.currentEvent?.type == .keyDown { wantsFocus = false; return }
            if (window.firstResponder as? NSTextView)?.isFieldEditor == true { wantsFocus = false; return }
            // A jump from a search result closes search, and the message has the keys.
            if (window.firstResponder as? MacTimelineTableView)?.timeline?.timeline?.highlightedID != nil { wantsFocus = false; return }
            focus()
        }
    }

    // AppKit shows an inline prediction as marked text too, after the caret, and marks it with this attribute.
    private static let completion = NSAttributedString.Key("NSTextCompletion")
    private var marksSuggestion = false
    private var isComposing: Bool { hasMarkedText() && !marksSuggestion }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        marksSuggestion = Self.isSuggestion(string)
    }

    static func isSuggestion(_ marked: Any) -> Bool {
        guard let text = marked as? NSAttributedString, text.length > 0 else { return false }
        return text.attribute(completion, at: text.length - 1, effectiveRange: nil) != nil
    }

    // Keeps the composed text, but never a suggestion nobody accepted.
    func commitMarkedText() {
        if marksSuggestion, hasMarkedText() {
            let start = markedRange().location, typed = NSRange(location: start, length: max(0, selectedRange().location - start))
            setMarkedText((string as NSString).substring(with: typed), selectedRange: NSRange(location: typed.length, length: 0),
                          replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        unmarkText()
        inputContext?.discardMarkedText()
    }

    override func keyDown(with event: NSEvent) {
        keyEvent = event
        defer { keyEvent = nil }
        // Command-Return has no key binding, so it would never reach `doCommand`. Not while an input method composes.
        if event.keyCode == 36 || event.keyCode == 76, event.modifierFlags.contains(.command), !isComposing {
            actions?.send()
            return
        }
        super.keyDown(with: event)
    }

    // Runs after the input method saw the key, so a Return or Esc confirming a composition never gets here.
    override func doCommand(by selector: Selector) {
        if handleCommand(selector, modifiers: (keyEvent ?? NSApp.currentEvent)?.modifierFlags ?? []) { return }
        super.doCommand(by: selector)
    }

    func handleCommand(_ selector: Selector, modifiers: NSEvent.ModifierFlags) -> Bool {
        switch selector {
        case #selector(insertNewline(_:)):
            if isComposing { unmarkText(); return true }
            if modifiers.contains(.shift) || modifiers.contains(.option) {
                insertNewlineIgnoringFieldEditor(nil)
            } else {
                actions?.send()
            }
            return true
        case #selector(moveUp(_:)):
            return string.isEmpty && !hasMarkedText() && actions?.editLast() == true
        // Tab and Shift-Tab move keyboard focus on, as in a text field; Option-Tab still types a tab.
        case #selector(insertTab(_:)):
            window?.selectNextKeyView(self)
            return true
        case #selector(insertBacktab(_:)):
            if let focusPrevious = actions?.focusPrevious { focusPrevious() } else { window?.selectPreviousKeyView(self) }
            return true
        case #selector(cancelOperation(_:)):
            return !hasMarkedText() && actions?.cancel() == true
        default:
            return false
        }
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        MacComposerAttachments.pasteboardTypes + super.readablePasteboardTypes
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if let attachments = MacComposerAttachments.read(from: pasteboard), actions?.attach(attachments) == true { return true }
        // A file or image type was picked only because it is listed first here: paste what a plain text view would
        // have picked instead, such as the text an image came with.
        if MacComposerAttachments.pasteboardTypes.contains(type) {
            guard let plain = pasteboard.availableType(from: super.readablePasteboardTypes) else { return false }
            return super.readSelection(from: pasteboard, type: plain)
        }
        return super.readSelection(from: pasteboard, type: type)
    }

    // Continuity Camera asks the responder chain for a view taking images or PDFs, then calls `readSelection(from:)`.
    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?) -> Any? {
        if sendType == nil, let returnType, returnType != .fileURL, MacComposerAttachments.pasteboardTypes.contains(returnType), actions?.canAttach() == true {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        MacComposerAttachments.pasteboardTypes + super.acceptableDragTypes
    }

    // Overriding `acceptableDragTypes` does not register them; without this a file drag is never routed here.
    override func updateDragTypeRegistration() {
        super.updateDragTypeRegistration()
        registerForDraggedTypes(acceptableDragTypes)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if let attachments = MacComposerAttachments.read(from: sender.draggingPasteboard), actions?.attach(attachments) == true { return true }
        return super.performDragOperation(sender)
    }
}

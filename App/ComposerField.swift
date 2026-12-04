import UIKit

extension ComposerState {
    var field: UITextView? { fieldAnchor.flatMap(Self.textView(behind:)) }

    static func textView(behind anchor: UIView) -> UITextView? {
        guard let window = anchor.window else { return nil }
        let frame = anchor.convert(anchor.bounds, to: window)
        func search(_ view: UIView) -> UITextView? {
            if let text = view as? UITextView, text.convert(text.bounds, to: window).intersects(frame) { return text }
            return view.subviews.lazy.compactMap(search).first
        }
        var ancestor = anchor.superview
        while let view = ancestor {
            if let found = search(view) { return found }
            ancestor = view.superview
        }
        return nil
    }

    // UIKit shows an inline prediction as marked text after the caret. An input method puts the caret after what it
    // marked, and moving it back changes no text.
    var suggestion: NSRange? {
        guard let field, let marked = field.markedTextRange, !marked.isEmpty, field.text == draft else { return nil }
        let start = field.offset(from: field.beginningOfDocument, to: marked.start)
        guard field.selectedRange == NSRange(location: start, length: 0) else { return nil }
        return NSRange(location: start, length: field.offset(from: marked.start, to: marked.end))
    }

    var typed: String {
        guard let withoutSuggestion, field?.markedTextRange != nil else { return draft }
        return withoutSuggestion
    }

    // A suggestion the user never picked stays out of the message, also when the tap on Send accepted it.
    func draftForSend() -> String {
        defer { draftAtSendTouch = nil }
        guard let touch = draftAtSendTouch, Date.now.timeIntervalSince(touch.at) < 2 else { return typed }
        if draft == touch.shown { return touch.typed }
        return TypedText.uncorrected(typed: touch.typed, current: typed) ?? typed
    }
}

// Floating and hardware keyboards report small heights and are not cached.
enum KeyboardHeightCache {
    private static let prefix = "attachmentKeyboard.height."

    @MainActor private static func key(for window: UIWindow) -> String {
        let size = window.bounds.size
        return prefix + "\(Int(size.width))x\(Int(size.height))|" + (window.traitCollection.verticalSizeClass == .compact ? "compact" : "regular")
    }

    @MainActor static func record(_ height: CGFloat, in window: UIWindow) {
        guard height > 170 else { return }
        UserDefaults.standard.set(Double(height), forKey: key(for: window))
    }

    @MainActor static func height(in window: UIWindow) -> CGFloat {
        let stored = UserDefaults.standard.double(forKey: key(for: window))
        if stored > 170 { return stored }
        let size = window.bounds.size
        let landscape = size.width > size.height
        if window.traitCollection.userInterfaceIdiom == .pad { return landscape ? 422 : 337 }
        if landscape || window.traitCollection.verticalSizeClass == .compact { return 208 }
        if size.height >= 926 { return 345 }
        if size.height <= 667 { return 260 }
        return 335
    }
}

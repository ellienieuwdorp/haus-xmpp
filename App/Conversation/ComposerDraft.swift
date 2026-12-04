import MessagingCore

@MainActor protocol DraftingComposer: AnyObject {
    var draft: String { get }
    var typed: String { get }
    var chatDraft: ChatDraft? { get set }
    // The message whose text the field holds: that text is never the chat's draft.
    var loadedEdit: String? { get set }
    var restoredDraft: String? { get set }
    func clearDraft()
    func restoreDraft(_ text: String)
}

extension DraftingComposer {
    var typed: String { draft }

    func recordDraft() {
        if loadedEdit == nil { chatDraft?.update(typed) }
    }

    func open(_ next: ChatDraft) {
        // Nothing the field does while it changes over counts as typing in either chat.
        chatDraft = nil
        defer { chatDraft = next }
        let text = next.text
        guard loadedEdit == nil, draft != text else { return }
        clearDraft()
        restoredDraft = text.isEmpty ? nil : text
        restoreDraft(text)
    }

    // The draft the edit replaced comes back. A saved edit already left the field, so what it holds now is new.
    func endEdit(saved: Bool = false) {
        guard loadedEdit != nil else { return }
        if !saved { clearDraft() }
        loadedEdit = nil
        if !draft.isEmpty { recordDraft() } else if let chatDraft { open(chatDraft) }
    }
}

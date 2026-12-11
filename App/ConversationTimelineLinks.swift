import SafariServices
import UIKit

enum LinkCommand { case open, call, message, share }

extension ConversationTimelineController {
    // A tap on a phone number asks first (Call, Send Message, Copy); the menu's Call calls directly.
    func handleLink(_ url: URL, _ command: LinkCommand, from source: UIView, at rect: CGRect) {
        guard presentedViewController == nil else { return }
        let destination = LinkOpening.destination(for: url, inAppBrowser: !LinkSettings.shared.openInSafari)
        switch (command, destination) {
        case (.share, _):
            let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            sheet.popoverPresentationController?.sourceView = source
            sheet.popoverPresentationController?.sourceRect = rect
            present(sheet, animated: true)
        case (.call, .phone(_, let call, _)):
            UIApplication.shared.open(call)
        case (.message, .phone(_, _, let message)):
            UIApplication.shared.open(message)
        case (.open, .phone(let number, let call, let message)):
            let sheet = UIAlertController(title: number, message: nil, preferredStyle: .actionSheet)
            sheet.addAction(UIAlertAction(title: "Call", style: .default) { _ in UIApplication.shared.open(call) })
            sheet.addAction(UIAlertAction(title: "Send message", style: .default) { _ in UIApplication.shared.open(message) })
            sheet.addAction(UIAlertAction(title: "Copy", style: .default) { _ in UIPasteboard.general.string = number })
            sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            sheet.popoverPresentationController?.sourceView = source
            sheet.popoverPresentationController?.sourceRect = rect
            present(sheet, animated: true)
        case (.open, .web(let page, inApp: true)):
            let browser = SFSafariViewController(url: page)
            browser.dismissButtonStyle = .close
            present(browser, animated: true)
        case (.open, .web(let page, inApp: false)), (.open, .map(let page)):
            UIApplication.shared.open(page)
        case (.open, .mail(let mail, let address)):
            UIApplication.shared.open(mail) { [weak self] opened in
                if !opened { self?.copied(address, because: "No mail app is set up on this iPhone, so the address was copied.") }
            }
        case (.open, .chat(let address)):
            onOpenChat(address)
        case (.open, .group(let room)):
            if !onOpenGroup(room) { copied(room, because: "This group can’t be joined here, so its address was copied.") }
        case (.open, .unsupported):
            copied(LinkOpening.copyText(for: url), because: "This link can’t be opened here, so it was copied.")
        default:
            break
        }
    }

    private func copied(_ text: String, because reason: String) {
        UIPasteboard.general.string = text
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: "Copied", message: reason, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

extension ConversationTimelineController {
    func presentActions(_ context: MessageActionsContext) -> Bool {
        guard presentedViewController == nil else { return false }
        guard MessageActionsOverlay.present(from: self, context: context,
                                            willDismiss: { [weak self] chosen in self?.actionsWillDismiss(chosen: chosen) ?? false },
                                            onDismiss: { [weak self] _ in self?.actionsDismissed() }) else { return false }
        actionsVisible = true
        // The bubble was measured with the keyboard up and the overlay covers the timeline.
        putKeyboardAwayForActions()
        return true
    }

    // The keyboard would cover the menu, so it slides away with UIKit's own animation under the blur. Nothing is laid
    // out synchronously: the overlay's snapshot never depended on where the timeline settles.
    private func putKeyboardAwayForActions() {
        attachmentKeyboard?.menuWillPresent() // attachment panel: remember it was up; endEditing below puts it away too
        guard view.keyboardLayoutGuide.layoutFrame.height > view.safeAreaInsets.bottom + 100 else { return }
        // The search field, which hides the composer, is outside this view.
        restoresKeyboard = !composerHost.view.isHidden
        view.window?.endEditing(true)
    }

    // The keyboard comes back only when nothing takes its place (reply and edit focus the composer; selection and the
    // unsend dialog keep it away). It then starts back under the fading blur, and true tells the overlay that the live
    // bubble lands where the press found it.
    private func actionsWillDismiss(chosen: MessageAction.Kind?) -> Bool {
        let keyboardFree = chosen?.returnsFocusToComposer ?? true
        defer { restoresKeyboard = false }
        // The attachment panel reopens itself instead when it was up before the menu.
        if attachmentKeyboard?.menuDismissed(composerTaken: !keyboardFree) == true { return true }
        guard restoresKeyboard, keyboardFree else { return false }
        onRestoreComposerFocus()
        return true
    }

    private func actionsDismissed() {
        actionsVisible = false
        heldUpdate?()
        heldUpdate = nil
    }
}

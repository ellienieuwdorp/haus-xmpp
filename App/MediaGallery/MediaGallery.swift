import MessageStore
import SwiftUI
import UIKit

@MainActor
enum MediaGallery {
    // `sourceView` answers, by message ID, the view showing that item on screen, asked again as it closes. `item` opens
    // the gallery at once instead of after its first read. `covering` hears true as it presents and false once it has
    // gone; a gallery that never opens tells it nothing.
    static func present(model: AppModel, chatID: String, messageID: String, item: ChatLibraryItem? = nil,
                        from presenter: UIViewController? = nil, covering: ((Bool) -> Void)? = nil,
                        sourceView: @escaping (String) -> UIView?) {
        guard let host = presenter ?? topMost(), host.presentedViewController == nil else { return }
        let opening = item ?? model.messages.first { $0.id == messageID && $0.chatID == chatID }.map(ChatLibraryItem.init)
        let gallery = MediaGalleryViewController(model: model, chatID: chatID, messageID: messageID, opening: opening, sourceView: sourceView)
        gallery.onClose = { covering?(false) }
        guard opening == nil else {
            covering?(true)
            host.present(gallery, animated: true)
            return
        }
        let account = model.accountID
        Task {
            guard await gallery.load(), model.accountID == account, host.presentedViewController == nil, host.viewIfLoaded?.window != nil else { return }
            covering?(true)
            host.present(gallery, animated: true)
        }
    }

    static func topMost() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var top = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

// Calls `changed` after each change to what `read` reads, until cancelled or released.
@MainActor
final class GalleryObservation {
    private var active = true
    private let read: @MainActor () -> Void
    private let changed: @MainActor () -> Void

    init(read: @escaping @MainActor () -> Void, changed: @escaping @MainActor () -> Void) {
        self.read = read
        self.changed = changed
        track()
    }

    func cancel() { active = false }

    private func track() {
        guard active else { return }
        withObservationTracking { read() } onChange: { [weak self] in
            // Called before the change: the reaction runs once it has.
            Task { @MainActor in
                guard let self, self.active else { return }
                self.changed()
                self.track()
            }
        }
    }
}

import MessageStore
import SwiftUI
import UIKit

// Opens a chat's photos and videos as a gallery that pages through all of them, zooming from the view that shows the
// opening item and back into the one showing the item on screen when it closes.
@MainActor
enum MediaGallery {
    // `sourceView` answers, by message ID, the view showing that item, or nil when none is on screen: the gallery asks
    // again as it closes, after paging. `item` is the opening item when the caller holds it, so the gallery opens at
    // once instead of after its first read. `presenter` defaults to the key window's top-most view controller.
    static func present(model: AppModel, chatID: String, messageID: String, item: ChatLibraryItem? = nil,
                        from presenter: UIViewController? = nil, sourceView: @escaping (String) -> UIView?) {
        guard let host = presenter ?? topMost(), host.presentedViewController == nil else { return }
        let opening = item ?? model.messages.first { $0.id == messageID && $0.chatID == chatID }.map(ChatLibraryItem.init)
        let gallery = MediaGalleryViewController(model: model, chatID: chatID, messageID: messageID, opening: opening, sourceView: sourceView)
        guard opening == nil else {
            host.present(gallery, animated: true)
            return
        }
        let account = model.accountID
        Task {
            guard await gallery.load(), model.accountID == account, host.presentedViewController == nil, host.viewIfLoaded?.window != nil else { return }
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

// Views behind SwiftUI thumbnails, by message ID, for the gallery to zoom from and back to; only one in a window counts.
@MainActor
final class MediaGallerySources {
    private final class Entry { weak var view: UIView? }
    private var entries: [String: Entry] = [:]

    func view(for messageID: String) -> UIView? {
        guard let view = entries[messageID]?.view, view.window != nil else { return nil }
        return view
    }

    fileprivate func register(_ view: UIView, for messageID: String) {
        let entry = Entry()
        entry.view = view
        entries = entries.filter { $0.value.view != nil && $0.value.view !== view }
        entries[messageID] = entry
    }
}

struct MediaGallerySource: UIViewRepresentable {
    let messageID: String
    let sources: MediaGallerySources

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { sources.register(view, for: messageID) }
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

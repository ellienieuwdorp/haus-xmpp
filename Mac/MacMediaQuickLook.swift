import MessageStore
import QuickLook
import SwiftUI

// What the Quick Look panel shows: one file, or a chat's photos and videos opened at one message, which the arrow keys
// page through.
enum MacQuickLookRequest: Equatable {
    case file(URL)
    case media(chatID: String, messageID: String)
}

extension View {
    // One per window: every Quick Look preview in a window shares the system panel.
    func macQuickLook(model: AppModel, request: Binding<MacQuickLookRequest?>) -> some View {
        modifier(MacQuickLookModifier(model: model, request: request))
    }
}

// The downloaded items of a chat's media library, as Quick Look's collection; an item without a file has no place in it.
enum MacQuickLookCollection {
    struct Entry: Equatable {
        let id: String
        let file: URL
    }

    // Each item this close to the selection is offered to the download policy, as the timeline offers what it shows.
    static let reach = 3

    static func entries(_ items: [ChatLibraryItem], file: (ChatLibraryItem) -> URL?) -> [Entry] {
        items.compactMap { item in file(item).map { Entry(id: item.id, file: $0) } }
    }

    static func neighbours(of id: String, in items: [ChatLibraryItem]) -> [ChatLibraryItem] {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return [] }
        return Array(items[max(0, index - reach)...min(items.count - 1, index + reach)])
    }

    // Which ends of the loaded window need their next page for the selection.
    static func wantedPages(for id: String, in items: [ChatLibraryItem], hasOlder: Bool, hasNewer: Bool) -> (older: Bool, newer: Bool) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return (false, false) }
        return (hasOlder && index < reach, hasNewer && items.count - 1 - index < reach)
    }
}

// A chat's photos and videos around the opened one. The collection grows as the library loads pages and as neighbours
// finish downloading.
@MainActor @Observable
final class MacMediaQuickLook {
    private let model: AppModel
    let library: ChatMediaLibrary
    private(set) var selection: URL?
    @ObservationIgnored private var selectedID: String

    init(model: AppModel, chatID: String, messageID: String) {
        self.model = model
        library = model.chatMediaLibrary(chatID: chatID, kind: .media)
        selectedID = messageID
    }

    var entries: [MacQuickLookCollection.Entry] { MacQuickLookCollection.entries(library.items) { model.localFile(for: $0) } }

    // False when the item cannot be shown: it is gone, not downloaded, or the account changed meanwhile.
    func open() async -> Bool {
        let account = model.accountID
        await library.start(around: selectedID)
        guard model.accountID == account, library.accountID == account else { return false }
        selection = entries.first { $0.id == selectedID }?.file
        await reachOut()
        return selection != nil
    }

    func select(_ file: URL) {
        guard let entry = entries.first(where: { $0.file == file }) else { return }
        selectedID = entry.id
        selection = file
        Task { await reachOut() }
    }

    private func reachOut() async {
        model.libraryItemsShown(MacQuickLookCollection.neighbours(of: selectedID, in: library.items), in: library.chatID)
        var wanted = MacQuickLookCollection.wantedPages(for: selectedID, in: library.items, hasOlder: library.hasOlder, hasNewer: library.hasNewer)
        if wanted.older { await library.loadOlder() }
        wanted = MacQuickLookCollection.wantedPages(for: selectedID, in: library.items, hasOlder: library.hasOlder, hasNewer: library.hasNewer)
        if wanted.newer { await library.loadNewer() }
        model.libraryItemsShown(MacQuickLookCollection.neighbours(of: selectedID, in: library.items), in: library.chatID)
    }
}

private struct MacQuickLookModifier: ViewModifier {
    let model: AppModel
    @Binding var request: MacQuickLookRequest?
    @State private var media: MacMediaQuickLook?

    func body(content: Content) -> some View {
        content
            .quickLookPreview(selection, in: files)
            .task(id: request) { await open(request) }
            // Another account's files never stay on screen.
            .onChange(of: model.accountID) { _, _ in close() }
    }

    private var files: [URL] {
        switch request {
        case .file(let url): [url]
        case .media: media?.entries.map(\.file) ?? []
        case nil: []
        }
    }

    private var selection: Binding<URL?> {
        Binding(get: {
            switch request {
            case .file(let url): url
            case .media: media?.selection
            case nil: nil
            }
        }, set: { file in
            guard let file else { return close() }
            media?.select(file)
        })
    }

    private func open(_ request: MacQuickLookRequest?) async {
        guard case .media(let chatID, let messageID) = request else {
            media = nil
            return
        }
        let opening = MacMediaQuickLook(model: model, chatID: chatID, messageID: messageID)
        media = opening
        let shown = await opening.open()
        guard self.request == request, media === opening else { return }
        if !shown { close() }
    }

    private func close() {
        request = nil
        media = nil
    }
}

// The overview in the inspector: its photos and videos open in Quick Look over the chat's media, as the timeline's do.
struct MacChatMediaPage: View {
    let model: AppModel
    let chatID: String
    @State private var quickLook: MacQuickLookRequest?

    var body: some View {
        VStack(spacing: 0) {
            MacInspectorHeader(title: "Media, Links and Docs")
            ChatMediaOverview(model: model, chatID: chatID)
        }
        .navigationBarBackButtonHidden()
        .environment(\.openChatMedia, ChatMediaOpenAction { request in
            quickLook = .media(chatID: request.library.chatID, messageID: request.item.id)
        })
        .environment(\.showInChat, ShowInChatAction { [model, chatID] item in
            model.conversationIntent = .message(chatID: chatID, id: item.id)
        })
        .macQuickLook(model: model, request: $quickLook)
    }
}

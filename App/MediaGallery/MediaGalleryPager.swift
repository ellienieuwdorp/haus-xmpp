import Foundation
import MessageStore

// What a chat's media gallery shows, held by message ID so a page loaded before it, a refresh or a retraction never
// moves the item being looked at. Items are oldest first: the next page is the newer item, as in Photos.
@MainActor
final class MediaGalleryPager {
    enum Change: Equatable {
        case none
        // Items came or went; the current item stays.
        case items
        // The current item went; this one replaces it.
        case moved(String)
        case close
    }

    // A page this close to a loaded end asks for the next page of the library.
    static let prefetchDistance = 3

    let library: ChatMediaLibrary
    private weak var source: (any ChatLibrarySource)?
    private(set) var items: [ChatLibraryItem] = []
    private(set) var currentID: String
    private(set) var isClosed = false
    private var opened = false

    init(library: ChatMediaLibrary, source: any ChatLibrarySource, showing messageID: String) {
        self.library = library
        self.source = source
        currentID = messageID
    }

    var current: ChatLibraryItem? { index(of: currentID).map { items[$0] } }

    func index(of id: String) -> Int? { items.firstIndex { $0.id == id } }

    func item(before id: String) -> ChatLibraryItem? {
        guard let index = index(of: id), index > 0 else { return nil }
        return items[index - 1]
    }

    func item(after id: String) -> ChatLibraryItem? {
        guard let index = index(of: id), index + 1 < items.count else { return nil }
        return items[index + 1]
    }

    // The item's place among all of the chat's media, once both ends are loaded; nil while either end is unknown.
    func position(of id: String) -> (number: Int, count: Int)? {
        guard !library.hasOlder, !library.hasNewer, let index = index(of: id) else { return nil }
        return (index + 1, items.count)
    }

    // Loads the window around the opening item. `.close` when it cannot be shown.
    func open() async -> Change {
        await library.start(around: currentID)
        opened = true
        let change = sync()
        guard change != .close, current != nil else { return close() }
        return change
    }

    func show(_ id: String) {
        guard !isClosed, index(of: id) != nil else { return }
        currentID = id
    }

    // Which ends need their next page for the current item.
    var wantedPages: (older: Bool, newer: Bool) {
        guard let index = index(of: currentID) else { return (false, false) }
        return (library.hasOlder && index < Self.prefetchDistance, library.hasNewer && items.count - 1 - index < Self.prefetchDistance)
    }

    func prefetch() async -> Change {
        var change = sync()
        if wantedPages.older {
            await library.loadOlder()
            change = merge(change, sync())
        }
        if wantedPages.newer {
            await library.loadNewer()
            change = merge(change, sync())
        }
        return change
    }

    // Takes the library's items. A current item that went is replaced by its nearest surviving neighbour, the newer one
    // first; another account, an emptied library or no neighbour closes the gallery.
    func sync() -> Change {
        guard !isClosed else { return .close }
        guard let source, source.accountID == library.accountID else { return close() }
        guard opened else { return .none }
        let fresh = library.items
        guard !fresh.isEmpty else { return close() }
        guard fresh != items else { return .none }
        let previous = items
        items = fresh
        if index(of: currentID) != nil { return .items }
        let kept = Set(fresh.map(\.id))
        guard let at = previous.firstIndex(where: { $0.id == currentID }),
              let neighbour = previous[(at + 1)...].first(where: { kept.contains($0.id) }) ?? previous[..<at].last(where: { kept.contains($0.id) })
        else { return close() }
        currentID = neighbour.id
        return .moved(neighbour.id)
    }

    private func close() -> Change {
        isClosed = true
        return .close
    }

    private func merge(_ first: Change, _ second: Change) -> Change {
        switch (first, second) {
        case (.close, _), (_, .close): .close
        case (_, .moved(let id)): .moved(id)
        case (.moved(let id), _): .moved(id)
        case (.items, _), (_, .items): .items
        default: .none
        }
    }
}

import MessageStore
import XCTest
@testable import HausXMPP

@MainActor
final class MediaGalleryPagerTests: XCTestCase {
    private static let account = "me@example.org"
    private static let peer = "alex@example.org"

    // A chat's photos in memory, paged as the store pages them: oldest first, cursors at the ends of each page.
    private final class Chat: ChatLibrarySource {
        var accountID = MediaGalleryPagerTests.account
        var photos: [StoredMessage]

        init(_ count: Int) { photos = (0..<count).map(MediaGalleryPagerTests.photo) }

        func remove(_ ids: Int...) { photos.removeAll { ids.map { "m\($0)" }.contains($0.id) } }

        func chatLibraryPage(accountID: String, chatID: String, kind: ChatLibraryKind, window: ChatLibraryWindow,
                             limit: Int) async throws -> ChatLibraryPage {
            await Task.yield()
            let range: Range<Int>
            switch window {
            case .newest:
                range = max(0, photos.count - limit)..<photos.count
            case .before(let cursor):
                let end = photos.firstIndex { !Self.precedes($0, cursor) } ?? photos.count
                range = max(0, end - limit)..<end
            case .after(let cursor):
                let start = photos.firstIndex { Self.follows($0, cursor) } ?? photos.count
                range = start..<min(photos.count, start + limit)
            case .around(let id):
                guard let at = photos.firstIndex(where: { $0.id == id }) else { throw CancellationError() }
                range = max(0, at - limit)..<min(photos.count, at + limit + 1)
            case .span(let from, let through):
                let start = from.flatMap { cursor in photos.firstIndex { !Self.precedes($0, cursor) } } ?? 0
                let end = through.flatMap { cursor in photos.firstIndex { Self.follows($0, cursor) } } ?? photos.count
                range = start..<max(start, end)
            }
            let page = Array(photos[range])
            return ChatLibraryPage(items: page, older: range.lowerBound > 0 ? page.first.map(ChatLibraryCursor.init) : nil,
                                   newer: range.upperBound < photos.count ? page.last.map(ChatLibraryCursor.init) : nil)
        }

        private static func precedes(_ message: StoredMessage, _ cursor: ChatLibraryCursor) -> Bool { message.sentAt < cursor.sentAt }
        private static func follows(_ message: StoredMessage, _ cursor: ChatLibraryCursor) -> Bool { message.sentAt > cursor.sentAt }
    }

    private static func photo(_ index: Int) -> StoredMessage {
        StoredMessage(id: "m\(index)", accountID: account, chatID: peer, senderID: peer, body: "", sentAt: Date(timeIntervalSince1970: Double(index)),
                      attachment: StoredAttachment(name: "\(index).jpg", mediaType: "image/jpeg", size: 1, hash: "", secret: Data([1])))
    }

    // The library and the pager hold their source weakly, as they hold the model: the test keeps it.
    private var chats: [Chat] = []

    private func pager(_ chat: Chat, showing id: String, pageSize: Int = 6) -> MediaGalleryPager {
        chats.append(chat)
        let library = ChatMediaLibrary(source: chat, accountID: Self.account, chatID: Self.peer, kind: .media, pageSize: pageSize)
        return MediaGalleryPager(library: library, source: chat, showing: id)
    }

    private func ids(_ pager: MediaGalleryPager) -> [String] { pager.items.map(\.id) }

    func testItOpensOnTheTappedItemWithTheNewerItemNextAndKnowsItsPlaceOnceBothEndsAreLoaded() async {
        let whole = pager(Chat(5), showing: "m2")
        let opened = await whole.open()
        XCTAssertEqual(opened, .items)
        XCTAssertEqual(whole.current?.id, "m2")
        XCTAssertEqual(whole.item(after: "m2")?.id, "m3", "the next page is the newer item, as in Photos")
        XCTAssertEqual(whole.item(before: "m2")?.id, "m1")
        XCTAssertNil(whole.item(before: "m0"))
        XCTAssertNil(whole.item(after: "m4"))
        XCTAssertEqual(whole.position(of: "m2")?.number, 3)
        XCTAssertEqual(whole.position(of: "m2")?.count, 5)

        let part = pager(Chat(40), showing: "m20")
        _ = await part.open()
        XCTAssertEqual(ids(part), ["m17", "m18", "m19", "m20", "m21", "m22", "m23"])
        XCTAssertNil(part.position(of: "m20"), "no count while either end is still unknown")
    }

    func testPagingNearAnEdgeLoadsTheNextPageAndKeepsTheCurrentItemWhenItemsArriveBeforeIt() async {
        let pager = pager(Chat(40), showing: "m20")
        _ = await pager.open()
        XCTAssertFalse(pager.wantedPages.older || pager.wantedPages.newer, "three items either side: nothing yet")

        pager.show("m18")
        XCTAssertTrue(pager.wantedPages.older)
        XCTAssertFalse(pager.wantedPages.newer)
        let change = await pager.prefetch()
        XCTAssertEqual(change, .items)
        XCTAssertEqual(pager.current?.id, "m18", "items inserted before it never move the current item")
        XCTAssertEqual(pager.items.first?.id, "m11")
        XCTAssertEqual(pager.item(before: "m18")?.id, "m17")

        pager.show("m22")
        XCTAssertTrue(pager.wantedPages.newer)
        _ = await pager.prefetch()
        XCTAssertEqual(pager.items.last?.id, "m29")
        XCTAssertEqual(pager.current?.id, "m22")

        pager.show("missing")
        XCTAssertEqual(pager.current?.id, "m22", "only a loaded item can become current")
    }

    func testARetractedCurrentItemGivesWayToTheNewerNeighbourThenTheOlderAndTheLastOneCloses() async {
        let chat = Chat(4)
        let pager = pager(chat, showing: "m1")
        _ = await pager.open()

        chat.remove(1)
        await pager.library.refresh()
        XCTAssertEqual(pager.sync(), .moved("m2"))
        XCTAssertEqual(pager.current?.id, "m2")

        chat.remove(0, 1, 2)
        pager.show("m3")
        chat.remove(3)
        chat.photos.append(MediaGalleryPagerTests.photo(5))
        await pager.library.refresh()
        XCTAssertEqual(pager.sync(), .close, "no neighbour of the retracted item is left")
        XCTAssertTrue(pager.isClosed)

        let older = Chat(3)
        let last = self.pager(older, showing: "m2")
        _ = await last.open()
        older.remove(2)
        await last.library.refresh()
        XCTAssertEqual(last.sync(), .moved("m1"), "the newest item gives way to the older one")

        older.remove(0, 1)
        await last.library.refresh()
        XCTAssertEqual(last.sync(), .close)
    }

    func testAnotherAccountClosesTheGallery() async {
        let chat = Chat(4)
        let pager = pager(chat, showing: "m1")
        _ = await pager.open()
        XCTAssertEqual(pager.sync(), .none)

        chat.accountID = "other@example.org"
        XCTAssertEqual(pager.sync(), .close)
        XCTAssertEqual(pager.sync(), .close, "a closed gallery stays closed")

        // The model empties every library of the previous account the moment it changes.
        let registry = ChatLibraryRegistry()
        let switched = Chat(4)
        let other = self.pager(switched, showing: "m1")
        registry.add(other.library)
        _ = await other.open()
        registry.accountChanged(to: "other@example.org")
        XCTAssertEqual(other.sync(), .close)
    }

    func testAnItemNoLongerInTheChatNeverOpens() async {
        let chat = Chat(4)
        let pager = pager(chat, showing: "m9")
        let opened = await pager.open()
        XCTAssertEqual(opened, .close)

        let empty = self.pager(Chat(0), showing: "m0")
        let none = await empty.open()
        XCTAssertEqual(none, .close)
    }
}

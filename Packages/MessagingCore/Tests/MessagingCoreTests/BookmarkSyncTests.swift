import Foundation
import MessageStore
import Testing
import XMPPProtocol
@testable import MessagingCore

struct BookmarkSyncTests {
    // The account's list on the server, and the rooms this device is in.
    private actor Server {
        var list: [String: XMPPBookmark]?
        var published: [String] = []
        var asked: [[String]] = []
        init(_ list: [XMPPBookmark]?) { self.list = list.map { Dictionary(uniqueKeysWithValues: $0.map { ($0.room, $0) }) } }
        func set(_ list: [XMPPBookmark]?) { self.list = list.map { Dictionary(uniqueKeysWithValues: $0.map { ($0.room, $0) }) } }
        func entries(_ rooms: [String]) -> [XMPPBookmark]? { asked.append(rooms); return list.map { list in rooms.compactMap { list[$0] } } }
        func rooms() -> [String] { (list ?? [:]).keys.sorted() }
        func publish(_ room: String, _ nickname: String) -> Bool {
            published.append(room)
            list = (list ?? [:]).merging([room: XMPPBookmark(room: room, autojoin: true, nickname: nickname)]) { $1 }
            return true
        }
    }

    private let account = "alice@localhost", a = "a@rooms.localhost", b = "b@rooms.localhost"

    private func fixture(_ list: [XMPPBookmark]?, joined: [String]) async throws -> (MessageStore, Server, BookmarkSync) {
        let store = try MessageStore(url: FileManager.default.temporaryDirectory.appending(path: "bookmarks-\(UUID()).sqlite"))
        for room in joined { try await store.upsertChat(accountID: account, chatID: room, title: room) }
        let server = Server(list), account = account
        let sync = BookmarkSync(account: account, store: store, operations: .init(
            entries: { await server.entries($0) }, rooms: { await server.rooms() }, publish: { await server.publish($0, $1) },
            joined: { Set(joined).subtracting(try await store.roomBookmarks(accountID: account).filter { !$0.value }.keys) }))
        return (store, server, sync)
    }

    @Test func aRoomGoesOnTheListOnceAndLeavingItElsewhereIsFollowed() async throws {
        let (store, server, sync) = try await fixture(nil, joined: [a, b])
        for room in [a, b, a] { #expect(try await sync.joined(room, nickname: "Ali")) }
        #expect(await server.published == [a, b])
        #expect(try await sync.leftElsewhere() == [])
        // One device left `a` by removing its entry, another left `b` by turning it off.
        await server.set([XMPPBookmark(room: b, autojoin: false)])
        #expect(try await sync.leftElsewhere().sorted() == [a, b])
        // A join already on its way to the room does not stand.
        #expect(try await !sync.joined(a, nickname: "Ali"))
        #expect(try await store.roomBookmarks(accountID: account) == [a: false, b: false])
        // Joined again on another device.
        #expect(try await sync.apply([XMPPBookmark(room: a, autojoin: true)]).joinable.map(\.room) == [a])
        #expect(await server.published == [a, b])
    }

    @Test func entriesOfOtherClientsAreNeverRewrittenAndAMissingListLeavesNothing() async throws {
        let (store, server, sync) = try await fixture([XMPPBookmark(room: a, autojoin: false), XMPPBookmark(room: b, autojoin: true)], joined: [a, b])
        for room in [a, b] { #expect(try await sync.joined(room, nickname: "Ali")) }
        #expect(await server.published.isEmpty)
        // `a` was never seen joined there, so its entry does not take us out of it.
        #expect(try await store.roomBookmarks(accountID: account) == [b: true])
        #expect(try await sync.apply([XMPPBookmark(room: a, autojoin: false)]) == .init())
        await server.set(nil)
        #expect(try await sync.leftElsewhere() == [])
        #expect(try await store.roomBookmarks(accountID: account) == [:])
    }

    // A room left while this device was joining it from the list does not go back on the list.
    @Test func aRoomJoinedFromTheListIsNeverPutBackThere() async throws {
        let (store, server, sync) = try await fixture([XMPPBookmark(room: b, autojoin: true)], joined: [a, b])
        #expect(try await !sync.joined(a, nickname: "Ali", fromList: true))
        #expect(try await sync.joined(b, nickname: "Ali", fromList: true))
        #expect(await server.published.isEmpty)
        #expect(try await store.roomBookmarks(accountID: account) == [a: false, b: true])
    }

    @Test func aHugeListIsReadInSmallPartsUpToALimit() async throws {
        // Rooms turned off come first and do not count towards the limit.
        let list = (1_000..<2_000).map { XMPPBookmark(room: "r\($0)@rooms.localhost", autojoin: $0 < 1_002 || $0 >= 1_200) }
        let (_, server, sync) = try await fixture(list, joined: [list[0].room])
        let found = try await sync.joinable(except: [list[1].room])
        #expect(found.count == BookmarkSync.joinsPerList)
        #expect(!found.contains { [list[0].room, list[1].room].contains($0.room) })
        #expect(await server.asked.allSatisfy { $0.count <= BookmarkSync.entriesPerQuery })
    }
}

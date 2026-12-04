import Foundation
import Testing
@testable import MessageStore

private let account = "me@example.org"
private let room = "trail@rooms.example.org"

struct RoomDetailsTests {
    @Test func theRoomsNameFollowsTheRoomUnlessTheUserGaveItOne() async throws {
        try await withEncryptedStore(account: account, chats: [(room, "trail"), ("other@rooms.example.org", "My walks")]) { store, _ in
            func title(_ room: String) async throws -> String? { try await store.chats(accountID: account).first { $0.id == room }?.title }
            for name in ["Trail crew", "Ridge crew"] {
                for id in [room, "other@rooms.example.org"] { try await store.setRoomDetails(accountID: account, room: id, name: name, subject: nil) }
                #expect(try await title(room) == name)
            }
            #expect(try await title("other@rooms.example.org") == "My walks")
            try await store.setRoomDetails(accountID: account, room: room, name: "", subject: nil)
            #expect(try await title(room) == "trail")
            // Nothing the user left or never joined comes back.
            #expect(try await !store.setRoomDetails(accountID: account, room: "gone@rooms.example.org", name: "Gone", subject: "x"))
            #expect(try await store.chats(accountID: account).count == 2)
        }
    }

    @Test func aReleasedStoreGainsTheSubjectAndKeepsItWhenOnlyTheNameIsKnown() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "rooms-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        try writePreviousReleaseStore(at: url, schema: 27)
        let store = try MessageStore(url: url)
        try await store.upsertChat(accountID: account, chatID: room, title: "trail")
        #expect(try await store.setRoomDetails(accountID: account, room: room, name: nil, subject: "Ridge walk"))
        #expect(try await !store.setRoomDetails(accountID: account, room: room, name: nil, subject: "Ridge walk"))
        #expect(try await store.setRoomDetails(accountID: account, room: room, name: "Trail crew", subject: nil))
        #expect(try await store.roomSubjects(accountID: account) == [room: "Ridge walk"])
        try await store.close()
    }
}

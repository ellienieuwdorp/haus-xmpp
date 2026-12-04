import Foundation
import MessageStore
import MessagingCore
import XMPPProtocol

// Nothing waits for this work. Joins run apart from the rest: a room that does not answer holds up only the joins after it.
@MainActor final class BookmarkWork {
    enum Lane { case list, joins }

    // Rooms that refused, by account, so a reconnect does not try them again.
    var refusedRooms: [String: Set<String>] = [:]
    // Rooms that let us in on this connection, and rooms joined on it because they were on the list.
    var admittedRooms: Set<String> = [], followedRooms: Set<String> = []
    var joinsWaitForKeys = false
    // Connections in a row that ended under one query. An answer over the stream's size limit ends every one that asks.
    var lost: [String: Int] = [:]
    private var last: [Lane: Task<Void, Never>] = [:]

    func run(_ lane: Lane, _ operation: @escaping @MainActor () async throws -> Void) {
        let previous = last[lane]
        last[lane] = Task {
            await previous?.value
            // The next connection asks again.
            try? await operation()
        }
    }
}

extension AppModel {
    @MainActor private struct BookmarkConnection {
        let account: String, client: XMPPClient, sync: BookmarkSync, isCurrent: () -> Bool
    }

    private func bookmarkWork(_ lane: BookmarkWork.Lane, _ operation: @escaping @MainActor (AppModel, BookmarkConnection) async throws -> Void) {
        guard !isDemo, let client, let store, let encryption = engine.encryption else { return }
        let account = accountID, token = engine.generation
        let sync = BookmarkSync(account: account, store: store, encryption: encryption, client: client)
        bookmarks.run(lane) { [weak self] in
            guard let self else { return }
            let connection = BookmarkConnection(account: account, client: client, sync: sync) { [weak self] in
                self?.engine.generation == token && self?.accountID == account
            }
            if connection.isCurrent() { try await operation(self, connection) }
        }
    }

    private func ask<Answer: Sendable>(_ query: String, _ connection: BookmarkConnection,
                                       _ operation: () async throws -> Answer) async throws -> Answer {
        let key = connection.account + " " + query
        guard await connection.client.isOnline, bookmarks.lost[key, default: 0] < 3 else { throw CancellationError() }
        do {
            let answer = try await operation()
            bookmarks.lost[key] = nil
            return answer
        } catch {
            if await !connection.client.isOnline, transportWanted, !quiescing { bookmarks.lost[key, default: 0] += 1 }
            throw error
        }
    }

    // Asked as the stream comes online, so the answer is usually there before the rejoin pass, which does not wait for it.
    func checkBookmarks(resumed: Bool) {
        (bookmarks.admittedRooms, bookmarks.followedRooms, bookmarks.joinsWaitForKeys) = ([], [], false)
        bookmarkWork(.list) { model, connection in
            // A resumed session can still be in a room that was left before it.
            if resumed { await model.leave(try await connection.sync.left(), connection) }
            await model.leave(try await model.ask("left", connection) { try await connection.sync.leftElsewhere() }, connection)
        }
    }

    func joinBookmarkedGroups() {
        bookmarks.joinsWaitForKeys = !encryptionReady
        bookmarkWork(.joins) { model, connection in
            let refused = model.bookmarks.refusedRooms[connection.account] ?? []
            await model.join(try await model.ask("rooms", connection) { try await connection.sync.joinable(except: refused) }, connection)
        }
    }

    func joinGroupsWaitingForKeys() { if bookmarks.joinsWaitForKeys { joinBookmarkedGroups() } }

    func bookmarksChanged(_ changed: [XMPPBookmark]) {
        bookmarkWork(.list) { model, connection in
            let changes = try await connection.sync.apply(changed)
            await model.leave(changes.left, connection)
            guard connection.isCurrent(), !changes.joinable.isEmpty else { return }
            model.bookmarkWork(.joins) { model, connection in await model.join(changes.joinable, connection) }
        }
    }

    // What is known about a room is kept with its chat, which a first join adds after the room let us in.
    func groupAdmitted(_ room: String) {
        guard groupChats[room]?.joined == true, chats.contains(where: { $0.id == room }), bookmarks.admittedRooms.insert(room).inserted else { return }
        let fromList = bookmarks.followedRooms.contains(room)
        bookmarkWork(.list) { model, connection in
            guard let current = await connection.client.groupRoomNickname(room), connection.isCurrent() else { return }
            let nickname = current == connection.account ? model.nickname(in: room, account: connection.account) : current
            let stays = try await model.ask("joined", connection) { try await connection.sync.joined(room, nickname: nickname, fromList: fromList) }
            if !stays { await model.leave([room], connection) }
        }
    }

    // A join the user asks for outweighs having left on another device.
    func willJoinGroup(_ room: String, account: String, fromList: Bool) async throws {
        bookmarks.admittedRooms.remove(room)
        if fromList { bookmarks.followedRooms.insert(room) } else { bookmarks.followedRooms.remove(room) }
        try await store?.setRoomBookmark(accountID: account, room: room, nil)
    }

    func noteLeftGroups(store: MessageStore, account: String) async throws {
        let known = try await store.roomBookmarks(accountID: account)
        guard accountID == account else { return }
        for (room, joined) in known where !joined { updateGroup(room) { $0.noteRemoval(.left) } }
    }

    private func leave(_ rooms: [String], _ connection: BookmarkConnection) async {
        for room in rooms where connection.isCurrent() {
            updateGroup(room) { $0.noteRemoval(.left) }
            // Fails only without a connection. A session that resumes leaves again, and a new one does not join.
            try? await connection.client.leaveGroupRoom(room, nickname: nickname(in: room, account: connection.account))
        }
    }

    private func join(_ bookmarks: [XMPPBookmark], _ connection: BookmarkConnection) async {
        for bookmark in bookmarks where connection.isCurrent() {
            // Without an answer a room waits for the next connection and holds up no other.
            try? await join(bookmark, connection)
        }
    }

    private func join(_ bookmark: XMPPBookmark, _ connection: BookmarkConnection) async throws {
        let room = bookmark.room
        guard encryptionReady, !isBlocked(room) else { return }
        // The list can have changed while the rooms before this one answered.
        guard try await ask("listed", connection, { try await connection.sync.isListed(room) }), connection.isCurrent() else { return }
        let possible = try await ask(room, connection) { try await connection.client.canJoinGroupRoom(room) }
        guard connection.isCurrent() else { return }
        let nickname = bookmark.nickname ?? nickname(in: room, account: connection.account)
        if possible, await joinGroup(room: room, nickname: nickname, quietly: true) != nil { return }
        if await connection.client.isOnline { bookmarks.refusedRooms[connection.account, default: []].insert(room) }
    }
}

import MessageStore
import OMEMO
import XMPPProtocol

/// Follows the XEP-0402 list the account's devices share. Entries that exist are read and never rewritten, and a room is left
/// only when its entry was seen before.
public struct BookmarkSync: Sendable {
    public struct Changes: Sendable, Equatable {
        /// Left on another device since.
        public var left: [String] = []
        /// On the list, and this device is not in them.
        public var joinable: [XMPPBookmark] = []
    }

    struct Operations: Sendable {
        // The entries that exist; nil when there is no list.
        var entries: @Sendable (_ rooms: [String]) async throws -> [XMPPBookmark]?
        var rooms: @Sendable () async throws -> [String]
        var publish: @Sendable (_ room: String, _ nickname: String) async throws -> Bool
        var joined: @Sendable () async throws -> Set<String>
    }

    // Entries carry other clients' data, so few are asked for at a time.
    static let entriesPerQuery = 25
    // More rooms than this wait for the next connection.
    static let joinsPerList = 100

    let account: String, store: MessageStore, operations: Operations

    public init(account: String, store: MessageStore, encryption: OMEMOService, client: XMPPClient, timeout: Duration = XMPPClient.iqTimeout) {
        self.init(account: account, store: store, operations: Operations(
            entries: { try await client.bookmarks(for: $0, timeout: timeout) }, rooms: { try await client.bookmarkedRooms() },
            publish: { try await client.publishBookmark(room: $0, nickname: $1) },
            joined: { Set(try await encryption.joinedGroupRooms(account: account).keys) }))
    }

    init(account: String, store: MessageStore, operations: Operations) {
        self.account = account; self.store = store; self.operations = operations
    }

    /// Every room known to have been left on another device.
    public func left() async throws -> [String] { try await store.roomBookmarks(accountID: account).filter { !$0.value }.keys.sorted() }

    /// The rooms another device left while this one was away.
    public func leftElsewhere() async throws -> [String] {
        let rooms = try await store.roomBookmarks(accountID: account).filter(\.value).keys.sorted()
        var left: [String] = []
        for group in groups(rooms) {
            guard let entries = try await operations.entries(group) else {
                // The server lost the whole list, which nobody does to leave. The rooms go back on it as they let us in.
                for room in rooms { try await store.setRoomBookmark(accountID: account, room: room, nil) }
                return []
            }
            let gone = Set(group).subtracting(entries.map(\.room)).sorted()
            left += try await apply(entries + gone.map { XMPPBookmark(room: $0, autojoin: false) }).left
        }
        return left
    }

    /// What entries say about rooms, whether fetched or pushed.
    public func apply(_ bookmarks: [XMPPBookmark]) async throws -> Changes {
        let known = try await store.roomBookmarks(accountID: account), joined = try await operations.joined()
        var changes = Changes()
        for bookmark in bookmarks {
            switch bookmark.autojoin {
            case true? where !joined.contains(bookmark.room):
                changes.joinable.append(bookmark)
            case true? where known[bookmark.room] == nil:
                try await store.setRoomBookmark(accountID: account, room: bookmark.room, true)
            case false? where known[bookmark.room] == true:
                try await store.setRoomBookmark(accountID: account, room: bookmark.room, false)
                changes.left.append(bookmark.room)
            default: break
            }
        }
        return changes
    }

    /// Rooms on the list that this device is not in, without those it already looked at.
    public func joinable(except seen: Set<String>) async throws -> [XMPPBookmark] {
        let joined = try await operations.joined()
        let rooms = try await operations.rooms().filter { !joined.contains($0) && !seen.contains($0) }
        var found: [XMPPBookmark] = []
        for group in groups(rooms) where found.count < Self.joinsPerList { found += try await apply(operations.entries(group) ?? []).joinable }
        return Array(found.prefix(Self.joinsPerList))
    }

    public func isListed(_ room: String) async throws -> Bool {
        try await operations.entries([room])?.contains { $0.room == room && $0.autojoin == true } ?? false
    }

    /// Puts a room that let us in on the list. False when another device left it meanwhile, so this one leaves too. A room
    /// joined `fromList` is never put back there.
    public func joined(_ room: String, nickname: String, fromList: Bool = false) async throws -> Bool {
        if let known = try await store.roomBookmarks(accountID: account)[room] { return known }
        let entries = try await operations.entries([room]), entry = entries?.first { $0.room == room }
        if fromList, entries != nil, entry == nil || entry?.autojoin == false {
            try await store.setRoomBookmark(accountID: account, room: room, false)
            return false
        }
        var listed = entry?.autojoin == true
        if entry == nil { listed = try await operations.publish(room, nickname) }
        if listed { try await store.setRoomBookmark(accountID: account, room: room, true) }
        return true
    }

    private func groups(_ rooms: [String]) -> [[String]] {
        stride(from: 0, to: rooms.count, by: Self.entriesPerQuery).map { Array(rooms[$0..<min($0 + Self.entriesPerQuery, rooms.count)]) }
    }
}

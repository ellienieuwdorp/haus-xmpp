import Foundation

enum GroupRoomRefreshDecision: Equatable {
    // Return the stored snapshot, zero IQs.
    case cached
    // One read; accept it without a second when it equals the last validated list.
    case readOnceExpecting([String])
    // Never validated on this connection: two agreeing reads.
    case readTwice
}

// Shared by every caller asking for the room meanwhile; cancelled only when every waiter was, or by `finish`.
struct GroupRoomRefresh: Sendable {
    let id: UUID
    let task: Task<XMPPGroupRoomSnapshot, any Error>
    var waiters: Int
}

// A caller that must read never joins a refresh that may answer from the cache.
struct GroupRoomRefreshKey: Hashable, Sendable {
    let room: String
    let reusesValidation: Bool

    // Most thorough first.
    static func joinable(room: String, reusingValidation: Bool) -> [GroupRoomRefreshKey] {
        let reading = GroupRoomRefreshKey(room: room, reusesValidation: false)
        return reusingValidation ? [reading, GroupRoomRefreshKey(room: room, reusesValidation: true)] : [reading]
    }
}

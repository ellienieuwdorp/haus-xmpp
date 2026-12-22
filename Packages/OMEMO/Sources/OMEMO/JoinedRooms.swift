import MessageStore

extension OMEMOService {
    /// The known rooms, without those the account left on another device.
    public func joinedGroupRooms(account: String) async throws -> [String: [String]] {
        let bookmarks = try await store.roomBookmarks(accountID: account)
        return try await knownGroupRooms(account: account).filter { bookmarks[$0.key] != false }
    }

    /// The room put the account out. Its member list stays, for messages held from before; the next one read there
    /// counts the account in again.
    public func noteRemoval(from room: String, account: String) async throws {
        try await gate.run {
            let (revision, old) = try await self.load(account)
            guard old.groupRooms[room] != nil, !old.removedRooms.contains(room) else { return }
            var state = old
            state.removedRooms.insert(room)
            try await self.save(state, revision: revision, account: account)
        }
    }

    func sharesGroup(with member: String, account: String, state: AccountEncryptionState) async throws -> Bool {
        let bookmarks = try await store.roomBookmarks(accountID: account)
        return state.groupRooms.contains { bookmarks[$0.key] != false && !state.removedRooms.contains($0.key) && $0.value.contains(member) }
    }
}

extension AccountEncryptionState {
    // Every list read names the account.
    mutating func noteMembers(_ members: [String], of room: String) {
        groupRooms[room] = members
        removedRooms.remove(room)
    }
}

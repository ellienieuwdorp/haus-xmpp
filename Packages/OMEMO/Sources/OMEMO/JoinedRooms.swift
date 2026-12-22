import MessageStore

extension OMEMOService {
    /// The known rooms, without those the account left on another device.
    public func joinedGroupRooms(account: String) async throws -> [String: [String]] {
        let bookmarks = try await store.roomBookmarks(accountID: account)
        return try await knownGroupRooms(account: account).filter { bookmarks[$0.key] != false }
    }

    /// The room put the account out. The next member list read there counts it in again.
    public func noteRemoval(from room: String, account: String) async throws {
        try await gate.run {
            let (revision, old) = try await self.load(account)
            guard old.groupRooms[room]?.contains(account) == true else { return }
            var state = old
            state.groupRooms[room]?.removeAll { $0 == account }
            try await self.save(state, revision: revision, account: account)
        }
    }

    func sharesGroup(with member: String, account: String, state: AccountEncryptionState) async throws -> Bool {
        let bookmarks = try await store.roomBookmarks(accountID: account)
        return state.groupRooms.contains { bookmarks[$0.key] != false && $0.value.contains(account) && $0.value.contains(member) }
    }
}

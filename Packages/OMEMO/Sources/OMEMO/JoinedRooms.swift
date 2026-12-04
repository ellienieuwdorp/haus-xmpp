import MessageStore

extension OMEMOService {
    /// The known rooms, without those the account left on another device.
    public func joinedGroupRooms(account: String) async throws -> [String: [String]] {
        let bookmarks = try await store.roomBookmarks(accountID: account)
        return try await knownGroupRooms(account: account).filter { bookmarks[$0.key] != false }
    }
}

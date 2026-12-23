import Foundation

extension MessageStore {
    /// Saves encryption state and runs `body` in one transaction, so no other process sees one without the other.
    public func savingEncryptionState<T: Sendable>(accountID: String, expectedRevision: Int, data: Data,
                                                   _ body: @Sendable (isolated MessageStore) throws -> T) throws -> T {
        try connection.transaction {
            try saveEncryptionState(accountID: accountID, expectedRevision: expectedRevision, data: data)
            return try body(self)
        }
    }
}

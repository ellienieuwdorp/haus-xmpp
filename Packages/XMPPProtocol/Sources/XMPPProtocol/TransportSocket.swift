import Foundation
import Network

// The client's NWConnection, readable from any thread; `lock` guards `connection` and `viable`. NWConnection's cancel and
// start may be called from any thread, and its callbacks run on `queue`.
final class TransportSocket: @unchecked Sendable {
    let queue: DispatchQueue
    private let lock = NSLock()
    private var connection: NWConnection?
    private var viable = true

    init(label: String) { queue = DispatchQueue(label: label) }

    func set(_ connection: NWConnection?) {
        lock.withLock { self.connection = connection; viable = true }
        connection?.viabilityUpdateHandler = { [weak self, weak connection] in self?.changed(connection, viable: $0) }
    }

    private func changed(_ connection: NWConnection?, viable: Bool) {
        lock.withLock { if connection === self.connection { self.viable = viable } }
    }

    // False while the system says the socket's own route is gone, as when its Wi-Fi went away under it.
    var isViable: Bool { lock.withLock { viable } }

    func cancel() { lock.withLock { connection }?.cancel() }
}

extension XMPPClient {
    /// Cancels the socket at once from any context: no farewell, and no wait for the actor. For a deadline that cannot
    /// wait for `disconnectAndWait`; the reader then ends the stream as for any socket failure, so the owner still joins
    /// its consumer and reader as usual.
    public nonisolated func abort() {
        socket.cancel()
    }

    // The message's outbox row already counts as possibly sent, so cancelling its sender must not keep it from the journal.
    func submit(_ xml: String, groupSnapshot: XMPPGroupRoomSnapshot? = nil) async throws {
        let token = generation
        try await Task {
            guard generation == token else { throw XMPPClientError.connectionClosed }
            try await write(xml, groupSnapshot: groupSnapshot)
        }.value
    }

    /// Whether a message written on this stream still waits for the server to accept it (`requestAcknowledgement`).
    public func awaitsAcknowledgement() async -> Bool {
        guard isOnline, let streamManagement else { return false }
        return await streamManagement.awaitsMessageAcknowledgement()
    }
}

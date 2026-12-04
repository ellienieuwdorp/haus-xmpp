import Foundation

extension XMPPClient {
    // TCP may take seconds to repeat what a live socket lost in a handover, so only one whose route is gone gets less time.
    static let lostRouteTimeout: Duration = .seconds(4)

    /// `probeLiveness` after the network path changed under the stream.
    public func probeAfterPathChange() async -> Bool {
        await probeLiveness(within: socket.isViable ? Self.probeTimeout : Self.lostRouteTimeout)
    }

    /// Asks the server for proof of life now, for a caller with reason to doubt the socket (a server push means an
    /// overdue acknowledgement). Any inbound bytes within `limit` answer it; otherwise the stream ends so the owner
    /// reconnects. True when the stream answered. Time asleep does not count against it.
    public func probeLiveness(within limit: Duration) async -> Bool {
        guard phase == .online else { return false }
        let token = generation, seen = inboundActivity, deadline = SuspendingClock.now + limit
        // Started before the write: a send stuck on a dead socket ignores cancellation, but holds the probe no longer than
        // `limit`, since ending the stream cancels the socket and completes the send.
        let watchdog = Task { [weak self] in
            guard (try? await Task.sleep(until: deadline, clock: .suspending)) != nil else { return }
            await self?.endUnansweredProbe(token, seen: seen)
        }
        defer { watchdog.cancel() }
        do {
            try await withTaskCancellationHandler {
                if smOffered, streamManagement != nil { try await write("<r xmlns='urn:xmpp:sm:3'/>") }
                // Any answer arrives as inbound bytes, an error included; without one the watchdog ends the stream.
                else { Task { [weak self] in _ = try? await self?.requestIQ(type: "get", to: nil, payload: "<ping xmlns='urn:xmpp:ping'/>") } }
            } onCancel: { watchdog.cancel() }
        } catch {
            // A send that failed on this stream will not carry an answer either; a cancelled caller ends nothing.
            if !Task.isCancelled { endUnansweredProbe(token, seen: seen) }
            return false
        }
        while generation == token, phase == .online {
            if inboundActivity != seen { return true }
            guard SuspendingClock.now < deadline else {
                endUnansweredProbe(token, seen: seen)
                return false
            }
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return false }
        }
        return false
    }

    private func endUnansweredProbe(_ token: UUID, seen: UInt64) {
        guard generation == token, phase == .online, inboundActivity == seen else { return }
        finish("Connection lost", error: XMPPClientError.timedOut)
    }
}

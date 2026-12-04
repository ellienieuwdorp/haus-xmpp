import OMEMO
import os
import XMPPProtocol

extension SessionEngine {
    // After an outbox pass, beside the next one: a repair waits for other servers, and sending must not. What it queues
    // goes out in the pass it asks for.
    func startRepairs() {
        guard archiveWalkFinished, backgroundPhase == .foreground, wantsTransport, !quiescing, hasTransportOwnership, isReady,
              repairTask == nil, let client, let encryption else { return }
        let account = account, token = generation
        let rooms = delegate?.joinedRooms ?? [], blocked = delegate?.blocklist ?? XMPPBlocklist()
        repairTask = Task { [weak self] in
            var queued = 0
            do {
                queued = try await encryption.repairBrokenSessions(account: account, joinedRooms: rooms, blocked: blocked, transport: client) {
                    await Self.answers(client, after: $0)
                }
            } catch {
                Self.syncLog.notice("session repair stopped: \(String(describing: error), privacy: .public)")
            }
            guard let self else { return }
            self.repairTask = nil
            if self.generation == token, queued > 0 { self.startOutbox() }
        }
    }
}

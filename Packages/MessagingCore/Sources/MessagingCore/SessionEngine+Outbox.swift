import Foundation
import MessageStore
import OMEMO
import os
import XMPPProtocol

extension SessionEngine {
    // Only a contact's new keys are announced, so others are asked for again.
    static let holdRetryDelay: Duration = .seconds(60)

    /// No pass runs or waits to run.
    public var outboxIdle: Bool { drainTask == nil && !outboxRequested }

    /// Starts an outbox pass, or asks for one after the pass in flight. Runs only on a ready session that holds the
    /// lease and wants its transport, or in a background grace; a request made meanwhile is kept for the next ready
    /// connection.
    public func startOutbox() {
        outboxRequested = true
        graceWakeup.signal()
        guard hasTransportOwnership, transportWorkAllowed, drainTask == nil, isReady, delegate?.mayDrainOutbox ?? true,
              let client, let outboxSender, let encryption, let store else { return }
        outboxRequested = false
        let joinedGroups = delegate?.joinedRooms ?? []
        let account = account, walking = walking
        let token = generation
        let endActivity = delegate?.backgroundActivity("Send the outbox")
        if milestones.outboxStarted == nil { milestones.outboxStarted = .now }
        holdMayEnd = false
        let hooks = notingHolds(delegate?.outboxHooks(token: token) ?? OutboxDrain.Hooks(), token: token)
        drainTask = Task { [weak self] in
            defer { endActivity?() }
            let result: Result<Set<String>, any Error>
            do {
                let drain = OutboxDrain(account: account, client: client, encryption: encryption, store: store,
                                        sender: outboxSender, joinedGroups: joinedGroups, defersReceipts: walking)
                result = .success(try await drain.run(hooks))
            } catch {
                result = .failure(error)
            }
            await self?.outboxPassEnded(result, token: token)
        }
    }

    /// Tries held messages again. The pass in flight may have looked too early.
    public func retryHeldMessages() { if holdMayEnd || drainTask != nil { startOutbox() } }

    func notingHolds(_ hooks: OutboxDrain.Hooks, token: UUID) -> OutboxDrain.Hooks {
        var noting = hooks
        noting.hold = { [weak self] blocked in
            let held = hooks.hold(blocked)
            if let self, generation == token, !held.isSuperset(of: blocked.keys) { holdMayEnd = true }
            return held
        }
        noting.groupFailed = { [weak self] room, error in
            let held = hooks.groupFailed(room, error)
            if let self, generation == token, !held.contains(room) { holdMayEnd = true }
            return held
        }
        return noting
    }

    private func outboxPassEnded(_ result: Result<Set<String>, any Error>, token: UUID) async {
        await delegate?.outboxPassEnded(result, token: token)
        if generation == token { await scheduleRetry() }
        if generation == token, case .success(let held) = result { heldChats = held }
        drainTask = nil
        drainPasses += 1
        graceWakeup.signal()
        // A different account or session may have become ready while this attempt settled.
        if outboxRequested || generation != token { startOutbox() }
        if generation == token { delegate?.outboxIdle(token: token) }
        startRepairs()
    }

    // Without a ready session the request waits for the next one, as any other does.
    func scheduleRetry() async {
        let token = generation, now = wallClock()
        guard let store else { return }
        let returned = try? await store.nextRetry(accountID: account, after: now)
        guard generation == token else { return }
        let waits = [returned.map { Duration.seconds($0.timeIntervalSince(now)) }, holdMayEnd ? Self.holdRetryDelay : nil].compactMap(\.self)
        guard let wait = waits.min() else { return }
        let clock = clock, due = clock.now() + wait
        retryTimer?.cancel()
        retryTimer = Task { [weak self] in
            guard (try? await clock.sleep(due)) != nil else { return }
            self?.startOutbox()
        }
    }

    /// Publishes pending bundle changes, then starts the outbox: key transports are ordinary durable updates the
    /// drain sends.
    public func flushEncryptionControls(account: String, client: XMPPClient, logsLiveStore: Bool = true) async {
        guard self.account == account, self.client === client else { return }
        if logsLiveStore, walking, !liveStoredLogged {
            liveStoredLogged = true
            logFirstMessage()
            Self.syncLog.notice("live stored +\(self.syncElapsed(), privacy: .public) ms")
        }
        // A failed publication stays pending in the stored state, and the next flush publishes it. Before `.ready` the
        // identity check publishes it, and a server slow to answer would hold back every live message here.
        if isReady { try? await encryption?.flushBundlePublications(account: account, transport: client) }
        startOutbox()
    }

    func logFirstMessage() {
        guard !firstMessageLogged else { return }
        firstMessageLogged = true
        Self.syncLog.notice("first message +\(self.syncElapsed(), privacy: .public) ms")
    }
}

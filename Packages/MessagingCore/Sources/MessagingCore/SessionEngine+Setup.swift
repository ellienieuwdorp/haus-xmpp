import Foundation
import MessageStore
import OMEMO
import os
import XMPPProtocol

extension SessionEngine {
    func runSetup(_ connection: Connection, identityExists: Bool, resumed: Bool, carbonsInline: Bool) async {
        let (account, store, encryption) = (connection.account, connection.store, connection.encryption)
        let profiles = profiles
        let streamID: @Sendable () async -> String? = {
            // An unreadable snapshot reads as no stream: carbons are then enabled again.
            try? await StreamPersistence(store: store, accountID: account, encryption: encryption).load()?.streamID
        }
        let memory = profiles.memory(account: account, stream: resumed ? await streamID() : nil,
                                     uploadsFresh: delegate?.uploadsFresh(account: account) ?? false)
        if carbonsInline { profiles.carbonsEnabled(account: account, stream: await streamID()) }
        let setup = ConnectionSetup(identityExists: identityExists, resumed: resumed, memory: memory, carbonsInline: carbonsInline)
        // The stream ID is a store read; a newer connection may have started meanwhile.
        guard setupIsCurrent(connection.token) else { return }
        if resumed {
            let reused = "features=\(setup.skipsFeatures) carbons=\(setup.skipsCarbons) uploads=\(setup.skipsUploads)"
            Self.syncLog.notice("resume reuses \(reused, privacy: .public)")
        }
        delegate?.uploadDiscoveryStarted(discovers: !setup.skipsUploads)
        let operations = setupOperations(connection, streamID: streamID)
        let timings = timings
        await setup.run(operations: operations.timed(by: timings)) { [weak self] event in
            await self?.apply(event, connection)
        }
        if setupIsCurrent(connection.token) {
            let phases = timings.summary([.features, .carbons, .uploads, .keys, .rejoin, .walk, .retry])
            Self.syncLog.notice("setup finished +\(self.syncElapsed(), privacy: .public) ms \(phases, privacy: .public)")
        }
        guard setupIsCurrent(connection.token) else { return }
        // What fails waits for the next connection.
        try? await encryption.retractRetiredBundles(account: account, transport: connection.client)
    }

    // Every operation runs inside the setup task under the generation fence; none spawns an unstructured task.
    private func setupOperations(_ connection: Connection, streamID: @escaping @Sendable () async -> String?) -> ConnectionSetup.Operations {
        let (account, client, encryption, store, token) = (connection.account, connection.client, connection.encryption, connection.store, connection.token)
        let profiles = profiles, clock = clock
        let domain = account.split(separator: "@", maxSplits: 1).last.map(String.init) ?? ""
        return ConnectionSetup.Operations(
            features: {
                let found = try await ConnectionSetup.discoverFeatures(server: { try await client.discoveryFeatures(for: domain) },
                                                                       account: { try await client.discoveryFeatures() })
                if found.complete { profiles.discovered(found.features, account: account) }
                return found.features
            },
            enableCarbons: {
                try await client.setCarbonsEnabled()
                profiles.carbonsEnabled(account: account, stream: await streamID())
            },
            discoverUploads: { [weak self] in
                // Optional XEP-0363: only a completed answer changes what the attach button remembers.
                let discovery: Result<XMPPUploadService?, any Error>
                do { discovery = .success(try await client.uploadService()) } catch { discovery = .failure(error) }
                await self?.uploadsDiscovered(discovery, account: account, token: token)
            },
            initializeEncryption: {
                do { try await encryption.initialize(account: account, transport: client) } catch {
                    // A dead stream fails the check too; its disconnect follows.
                    if !(error is OMEMOError), await !Self.answers(client, after: error) { throw CancellationError() }
                    throw error
                }
            },
            rejoinGroups: { [weak self] in
                guard let self else { throw CancellationError() }
                // `.ready` has started the outbox; what follows it needs neither the rooms nor holds them back.
                async let afterReady: Void = self.afterReady(connection)
                do { try await self.rejoinKnownGroups(connection) } catch {
                    await afterReady
                    throw error
                }
                // Group messages queued offline waited for a joined room.
                await self.startOutbox()
                await afterReady
            },
            catchUp: { [weak self] progress in
                let outcome = try await ArchiveSynchronizer(store: store).synchronize(account: account, client: client, encryption: encryption) {
                    await progress(CatchUpProgress(archive: $0.archive, pages: $0.pages, messages: $0.messages))
                }
                // A refused or unanswered archive query keeps the connection; the next connection walks that archive again.
                guard !outcome.isComplete else { return }
                await self?.retryUnfinished(outcome.unfinishedRooms)
                let summary = "own=\(outcome.ownArchiveComplete) rooms=\(outcome.unfinishedRooms.count)"
                Logger(subsystem: "haus.xmpp.ios", category: "sync").notice("catch-up incomplete: \(summary, privacy: .public)")
            },
            retryPending: {
                // Rows that still fail stay pending for the next connection's retry.
                try? await encryption.retryPendingIncoming(account: account, transport: client)
            },
            catchUpAgain: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.catchUpAgain(connection)
            },
            pause: { try await clock.sleep(clock.now() + ConnectionSetup.retryDelay(attempt: $0)) })
    }

    static func answers(_ client: XMPPClient, after error: any Error) async -> Bool {
        if case XMPPClientError.timedOut = error { return await client.probeLiveness(within: .seconds(5)) }
        return await client.isOnline
    }

    // Clearing `archiveWalkFinished` keeps backfills and join boundaries off the single archive query. Rooms reflect what
    // other clients send live.
    func catchUpAgain(_ connection: Connection) async throws -> Bool {
        guard setupIsCurrent(connection.token) else { throw CancellationError() }
        guard wantsTransport, !quiescing, archiveWalkFinished, backfillTask == nil, joinBoundaryQueries == 0 else { return false }
        archiveWalkFinished = false
        let outcome = try await ArchiveSynchronizer(store: connection.store)
            .synchronize(account: connection.account, client: connection.client, encryption: connection.encryption, includingRooms: false)
        guard setupIsCurrent(connection.token) else { throw CancellationError() }
        archiveWalkFinished = true
        await roomsAdmitted(token: connection.token)
        startOutbox()
        await delegate?.readyRefresh()
        return outcome.ownArchiveComplete
    }

    private func uploadsDiscovered(_ discovery: Result<XMPPUploadService?, any Error>, account: String, token: UUID) async {
        await delegate?.uploadsDiscovered(discovery, account: account, token: token)
    }

    // In the setup child's task, so a `.disconnected` handled first has already cancelled it.
    func apply(_ event: ConnectionSetup.Event, _ connection: Connection) async {
        guard setupIsCurrent(connection.token) else { return }
        switch event {
        case .step(let step):
            delegate?.setupStep(step)
        case .ready:
            await ready(connection)
        case .catchingUp(let progress):
            catchingUp(progress, connection)
            if progress == nil { await roomsAdmitted(token: connection.token) }
        case .degraded(let step, let detail):
            Self.syncLog.notice("setup went on without \(step, privacy: .public): \(detail, privacy: .public)")
            guard step == ConnectionSetup.keysStep else { return }
            keysUnpublished = true
            delegate?.keysUnpublished(detail: detail)
        case .settled:
            milestones.settled = .now
            Self.syncLog.notice("settled +\(self.syncElapsed(), privacy: .public) ms")
            delegate?.setupSettled()
        case .failed(let step, let detail):
            walking = false
            delegate?.catchUpChanged(nil)
            if step == ConnectionSetup.archiveStep { Self.syncLog.notice("catch-up failed +\(self.syncElapsed(), privacy: .public) ms") }
            await setupFailed(step: step, detail: detail, client: connection.client, token: connection.token)
        }
    }

    private func ready(_ connection: Connection) async {
        let (account, client, token) = (connection.account, connection.client, connection.token)
        let late = keysUnpublished
        keysUnpublished = false
        isReady = true
        milestones.ready = .now
        delegate?.setupReady()
        Self.syncLog.notice("ready +\(self.syncElapsed(), privacy: .public) ms")
        await flushEncryptionControls(account: account, client: client, logsLiveStore: false)
        await delegate?.readyRefresh()
        guard setupIsCurrent(token) else { return }
        startOutbox()
        guard late else { return }
        await delegate?.outboxStartedAtReady(account: account, client: client, token: token)
        guard setupIsCurrent(token) else { return }
        // Setup's own retry may be over, and a request accepted since then opened nothing. What fails again stays pending.
        try? await connection.encryption.retryPendingIncoming(account: account, transport: client)
        guard setupIsCurrent(token) else { return }
        await flushEncryptionControls(account: account, client: client)
        guard setupIsCurrent(token) else { return }
        await delegate?.readyRefresh()
    }

    // Beside the rejoins, after the outbox started, so a server slow to answer holds back neither.
    private func afterReady(_ connection: Connection) async {
        let (account, client, token) = (connection.account, connection.client, connection.token)
        guard setupIsCurrent(token) else { return }
        // The result arrives as `.rosterItems` in stream order.
        async let roster: Void = fetchRoster(client)
        await delegate?.outboxStartedAtReady(account: account, client: client, token: token)
        await roster
    }

    // Roster pushes are answered only after a fetch on this stream.
    private func fetchRoster(_ client: XMPPClient) async {
        let start = ContinuousClock.now
        // A failed fetch leaves the roster unloaded; nothing else waits for it.
        _ = try? await client.fetchRoster()
        timings.add(.roster, since: start)
    }

    func catchingUp(_ progress: CatchUpProgress?, _ connection: Connection) {
        walking = progress != nil
        // First, before anything else reads it: a finished walk is `nil`.
        delegate?.catchUpChanged(progress)
        if let progress {
            catchUpByArchive[progress.archive ?? ""] = progress
            if progress.messages >= 1 { logFirstMessage() }
            return
        }
        let pages = catchUpByArchive.values.reduce(0) { $0 + $1.pages }
        let messages = catchUpByArchive.values.reduce(0) { $0 + $1.messages }
        let elapsed = syncElapsed(), rate = elapsed > 0 ? messages * 1000 / elapsed : 0
        let counts = "pages=\(pages) messages=\(messages) entries_per_s=\(rate) \(timings.summary([.reload, .notify]))"
        Self.syncLog.notice("catch-up finished +\(elapsed, privacy: .public) ms \(counts, privacy: .public)")
        milestones.caughtUp = .now
        archiveWalkFinished = true
        delegate?.walkFinished(account: connection.account, client: connection.client, token: connection.token)
        // Receipts the walk queued wait for a pass, and a quiet connection may start none.
        startOutbox()
    }

    private func rejoinKnownGroups(_ connection: Connection) async throws {
        let (account, client, token) = (connection.account, connection.client, connection.token)
        // However the pass ends, the owner rejoins a room that bounced meanwhile and was not just joined.
        var joined = Set<String>()
        defer { if setupIsCurrent(token) { delegate?.rejoinPassEnded(token: token, joined: joined) } }
        let rooms = try await connection.encryption.joinedGroupRooms(account: account)
        let restored = await client.restoredGroupRooms()
        let operations = RoomRejoins(restored: restored, confirm: { await client.confirmRestoredGroupRoom($0) },
                                     join: { try await client.joinGroupRoom($0, nickname: $1).joined })
        joined = try await rejoin(rooms, account: account, token: token, operations)
    }

    // What one pass does to a room, apart from the engine's own bookkeeping.
    struct RoomRejoins: Sendable {
        // A resume restored these, with our nickname in each.
        var restored: [String: String] = [:]
        var confirm: @Sendable (_ room: String) async -> Bool
        // Whether the room already counts us when it returns; usually its answer is still on the way.
        var join: @Sendable (_ room: String, _ nickname: String) async throws -> Bool
    }

    enum RejoinOutcome: Sendable { case joined, failed, cancelled }

    static let concurrentRejoins = 8

    // Every room at once, up to `concurrentRejoins`: each costs the membership read the walk's prelude already has in
    // flight, then one presence. A room the resume restored costs one self-ping instead, and joins only if that fails.
    // Returns the rooms joined or confirmed; one room's failure never ends the others.
    func rejoin(_ rooms: [String: [String]], account: String, token: UUID, _ operations: RoomRejoins) async throws -> Set<String> {
        guard setupIsCurrent(token), transportWorkAllowed else { throw CancellationError() }
        var pending = rooms.sorted(by: { $0.key < $1.key }).map { (room: $0.key, members: $0.value) }[...]
        var outcomes: [String: RejoinOutcome] = [:]
        await withTaskGroup(of: (String, RejoinOutcome).self) { group in
            var running = 0
            while true {
                while running < Self.concurrentRejoins, let next = pending.popFirst() {
                    running += 1
                    let room = next.room, members = next.members
                    group.addTask {
                        let outcome = await self.rejoin(room, members: members, account: account, token: token, operations)
                        return (room, outcome)
                    }
                }
                guard let (room, outcome) = await group.next() else { break }
                running -= 1
                outcomes[room] = outcome
            }
        }
        if outcomes.values.contains(.cancelled) || !setupIsCurrent(token) { throw CancellationError() }
        return Set(outcomes.filter { $0.value == .joined }.keys)
    }

    // The member list is read before the join is sent, so a room that put us out while offline answers only there.
    private static func meansRemoval(_ error: any Error) -> Bool {
        switch error {
        case XMPPGroupError.notMember, XMPPIQError.stanza(condition: "forbidden"),
             XMPPIQError.stanza(condition: "registration-required"): true
        default: false
        }
    }

    private func rejoin(_ room: String, members: [String], account: String, token: UUID, _ operations: RoomRejoins) async -> RejoinOutcome {
        guard setupIsCurrent(token), transportWorkAllowed else { return .cancelled }
        delegate?.roomRejoining(room, members: members)
        let nickname = delegate?.nickname(in: room, account: account) ?? String(account.prefix { $0 != "@" })
        // Mention detection is best effort.
        try? await store?.setGroupNickname(accountID: account, room: room, nickname: nickname)
        // A nickname changed meanwhile goes out as a join.
        if operations.restored[room] == nickname {
            let confirmed = await operations.confirm(room)
            guard setupIsCurrent(token) else { return .cancelled }
            if confirmed {
                delegate?.roomRejoined(room, joined: true)
                return .joined
            }
        }
        do {
            let joined = try await operations.join(room, nickname)
            guard setupIsCurrent(token) else { return .cancelled }
            delegate?.roomRejoined(room, joined: joined)
            return .joined
        } catch {
            guard setupIsCurrent(token) else { return .cancelled }
            if Self.meansRemoval(error) {
                // Safe to drop: the next connection's join is refused the same way.
                try? await encryption?.noteRemoval(from: room, account: account)
                guard setupIsCurrent(token) else { return .cancelled }
            }
            // No send until this room's own authenticated presence arrives; the walk fails closed without provenance.
            delegate?.roomRejoinFailed(room, error: error)
            return .failed
        }
    }
}

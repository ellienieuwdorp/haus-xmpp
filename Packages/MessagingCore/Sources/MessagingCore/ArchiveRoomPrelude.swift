import MessageStore
import OMEMO
import os
import XMPPProtocol

extension ArchiveSynchronizer {
    // `unchanged`: the newest entry is the checkpoint. `empty`: never walked, or the checkpoint's cursor is gone. Only
    // these skip the walk; anything else, a failed probe included, walks the room, which classifies the failure.
    enum RoomProbe: Sendable, Equatable {
        case unchanged
        case empty(ArchiveCheckpoint?)
        case unknown
    }

    struct RoomPrelude: Sendable {
        let room: String
        let refresh: Result<Void, any Error>
        let probe: RoomProbe
    }

    enum RoomStep: Sendable {
        case prepared(RoomPrelude)
        case admission(Bool)
    }

    /// What `rooms` archived since their walk. A room that admits us after its walk delivered nothing live before, so it
    /// is asked again from its own checkpoint. Returns the rooms not brought up to their newest entry.
    @discardableResult
    public func catchUp(account: String, rooms: Set<String>, client: XMPPClient, encryption: OMEMOService,
                        progress: (@Sendable (ArchiveSyncProgress) async -> Void)? = nil) async throws -> [String] {
        guard !rooms.isEmpty else { return [] }
        let operations = productionOperations(account: account, client: client, encryption: encryption, progress: progress).validatedByPages
        let unfinished = try await catchUp(account: account, rooms: rooms, operations: operations)
        // A failure stays pending in the state.
        try? await encryption.flushBundlePublications(account: account, transport: client)
        return unfinished
    }

    func catchUp(account: String, rooms: Set<String>, operations: ArchiveSyncOperations) async throws -> [String] {
        do {
            return try await withThrowingTaskGroup(of: RoomStep.self) { steps in
                let rooms = rooms.sorted()
                prepareRooms(rooms, account: account, operations: operations, in: &steps)
                return try await walkRooms(rooms, account: account, operations: operations, steps: &steps)
            }
        } catch {
            await operations.disconnect()
            throw error
        }
    }

    // Every room at once: its refresh, which a later join confirms with one read, and its probe. Probe results are never
    // processed and move no cursor, so acknowledging them owes nothing; a failed acknowledgement ends the walk.
    func prepareRooms(_ rooms: [String], account: String, operations: ArchiveSyncOperations,
                      in steps: inout ThrowingTaskGroup<RoomStep, any Error>) {
        guard operations.newestEntry != nil else { return }
        for room in rooms { steps.addTask { .prepared(try await prepareRoom(room, account: account, operations: operations)) } }
    }

    private func prepareRoom(_ room: String, account: String, operations: ArchiveSyncOperations) async throws -> RoomPrelude {
        async let probe = probeRoom(account: account, room: room, operations: operations)
        let refresh: Result<Void, any Error>
        do { refresh = .success(try await operations.refreshRoom(room)) } catch {
            refresh = .failure(error)
            // A silent room is not waited for twice; leaving cancels the probe, and a late answer to it is dropped.
            if case XMPPClientError.timedOut = error { return RoomPrelude(room: room, refresh: refresh, probe: .unknown) }
        }
        return RoomPrelude(room: room, refresh: refresh, probe: try await probe)
    }

    // As the preludes settle, so a room that does not answer holds back no other; in order without them. Returns the
    // rooms not brought up to their newest entry.
    func walkRooms(_ rooms: [String], account: String, operations: ArchiveSyncOperations,
                   steps: inout ThrowingTaskGroup<RoomStep, any Error>) async throws -> [String] {
        var unfinished: Set<String> = []
        func walk(_ prelude: RoomPrelude) async throws {
            if try await walkRoom(prelude, account: account, operations: operations) { unfinished.remove(prelude.room) }
            else { unfinished.insert(prelude.room) }
        }
        guard operations.newestEntry != nil else {
            for room in rooms { try await walk(prepareRoom(room, account: account, operations: operations)) }
            return rooms.filter(unfinished.contains)
        }
        var preparing = rooms.count, listening = operations.admissions != nil
        if let admissions = operations.admissions { steps.addTask { .admission(await admissions.arrived()) } }
        while preparing > 0 || (listening && operations.admissions?.holdsWalk == true), let step = try await steps.next() {
            switch step {
            case .prepared(let prelude):
                preparing -= 1
                try await walk(prelude)
            case .admission(let arrived):
                guard arrived, let admissions = operations.admissions else { listening = false; continue }
                let admitted = await admissions.take().sorted()
                preparing += admitted.count
                prepareRooms(admitted, account: account, operations: operations.validatedByPages, in: &steps)
                steps.addTask { .admission(await admissions.arrived()) }
            }
        }
        // What arrives from here on stays for the next look.
        steps.cancelAll()
        return unfinished.sorted()
    }

    // False leaves the room's checkpoint for the next connection.
    private func walkRoom(_ prelude: RoomPrelude, account: String, operations: ArchiveSyncOperations) async throws -> Bool {
        try Task.checkCancellation()
        // A prelude's failure counts here, after the own archive.
        if case .failure(let error) = prelude.refresh {
            guard await Self.endsOnlyThisArchive(error, room: prelude.room, operations: operations) else { throw error }
            Self.log.notice("room skipped before its archive walk: \(Self.describe(error), privacy: .public)")
            return false
        }
        if try await walkIsProvenEmpty(account: account, room: prelude.room, probe: prelude.probe) { return true }
        return try await synchronizePages(account: account, room: prelude.room, operations: operations)
    }

    private func probeRoom(account: String, room: String, operations: ArchiveSyncOperations) async throws -> RoomProbe {
        guard let newestEntry = operations.newestEntry else { return .unknown }
        let checkpoint = try await store.archiveCheckpoint(accountID: account, archiveID: room)
        let newest: XMPPArchiveNewest
        do { newest = try await newestEntry(room) } catch {
            if error is CancellationError { throw error }
            Self.log.notice("room probe failed, walking: \(Self.describe(error), privacy: .public)")
            return .unknown
        }
        if !newest.handledTokens.isEmpty { try await operations.acknowledge(newest.handledTokens) }
        guard let id = newest.id else { return .empty(checkpoint) }
        return checkpoint.map { $0.cursor == id } == true ? .unchanged : .unknown
    }

    // An empty archive records what the walk's empty newest page would: never walked, that the archive was empty;
    // under a checkpoint, what it finds once the cursor is refused and re-anchored, a possible gap (once per cursor).
    func walkIsProvenEmpty(account: String, room: String, probe: RoomProbe) async throws -> Bool {
        switch probe {
        case .unchanged:
            return true
        case .empty(nil):
            try await store.recordEmptyArchive(accountID: account, archiveID: room)
            return true
        case .empty(let checkpoint?):
            try await store.recordArchiveGap(accountID: account, archiveID: room, cursor: checkpoint.cursor, since: checkpoint.stamp)
            Self.log.notice("room archive empty under its checkpoint; recorded as a possible gap")
            return true
        case .unknown:
            return false
        }
    }
}

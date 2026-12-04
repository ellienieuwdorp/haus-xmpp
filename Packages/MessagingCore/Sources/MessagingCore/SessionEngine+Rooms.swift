import Foundation
import MessageStore
import OMEMO
import os
import XMPPProtocol

extension SessionEngine {
    // The walk takes the rooms itself while it runs.
    func roomsAdmitted(_ rooms: Set<String>? = nil, token: UUID) async {
        guard generation == token, archiveWalkFinished, let admitted = await client?.takeAdmittedRooms(among: rooms),
              generation == token else { return }
        admittedRooms.formUnion(admitted)
        startRoomCatchUp()
    }

    // The member list cannot be read while people keep joining, and a message that needs it is held meanwhile.
    func retryHeldMessages(in room: String, token: UUID) async {
        guard generation == token, archiveWalkFinished, let client, let encryption, let store else { return }
        let account = account
        func held() async throws -> [String] {
            try await store.pendingEncryptedIncomingSummaries(accountID: account).filter { $0.room == room }.map(\.sender)
        }
        do {
            let waiting = try await held()
            for sender in Set(waiting) { try await encryption.retryPendingIncoming(account: account, transport: client, sender: sender) }
            guard generation == token, try await held().count < waiting.count else { return }
            await flushEncryptionControls(account: account, client: client)
            guard generation == token else { return }
            await delegate?.readyRefresh()
        } catch {
            Self.syncLog.notice("held group messages still wait: \(ConnectionSetup.detail(error), privacy: .public)")
        }
    }

    func retryUnfinished(_ rooms: [String]) {
        let joined = delegate?.joinedRooms ?? []
        for room in rooms where joined.contains(room) && retriedRooms.insert(room).inserted { admittedRooms.insert(room) }
    }

    // What a room archived between its walk and our join reached no one. Runs in the backfill's place: both need the
    // connection's one archive query.
    func startRoomCatchUp() {
        guard !admittedRooms.isEmpty, archiveWalkFinished, backfillTask == nil, joinBoundaryQueries == 0,
              wantsTransport, !quiescing, hasTransportOwnership, let client, let encryption, let store else { return }
        let rooms = admittedRooms, account = account, token = generation
        admittedRooms = []
        backfillTask = Task { [weak self] in
            var unfinished: [String] = []
            let found = OSAllocatedUnfairLock(initialState: 0)
            do {
                let synchronizer = ArchiveSynchronizer(store: store)
                unfinished = try await synchronizer.catchUp(account: account, rooms: rooms, client: client, encryption: encryption) { page in
                    found.withLock { $0 = max($0, page.messages) }
                }
                let counts = "rooms=\(rooms.count) unfinished=\(unfinished.count)"
                Self.syncLog.notice("joined rooms caught up \(counts, privacy: .public)")
            } catch {
                Self.syncLog.error("joined rooms not caught up: \(ConnectionSetup.detail(error), privacy: .public)")
            }
            guard let self, self.generation == token else { return }
            self.retryUnfinished(unfinished)
            self.backfillTask = nil
            guard !Task.isCancelled else { return }
            // Other devices' read state may name these messages.
            if found.withLock({ $0 }) > 0 { self.delegate?.walkFinished(account: account, client: client, token: token) }
            self.startOutbox()
        }
    }
}

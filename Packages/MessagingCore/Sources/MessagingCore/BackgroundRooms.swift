import MessageStore
import OMEMO
import os
import XMPPProtocol

// A fresh bind replaced the session that sat in the rooms: they are rejoined beside the walk.
struct BackgroundRooms: Sendable {
    let account: String
    let client: XMPPClient
    let encryption: OMEMOService
    let store: MessageStore
    private let joined = CatchUpMark()

    // Never fails the run.
    func restore(push: XMPPPushConfiguration?, deadline: ContinuousClock.Instant, after ownArchiveWalked: CatchUpMark) async {
        let fresh = await !client.sessionResumed
        BackgroundSession.log.notice("background session resumed=\(!fresh, privacy: .public)")
        guard fresh else { return await joined.reach() }
        async let pushEnabled: Void = BackgroundSession.enablePush(push, client: client)
        await rejoin(deadline: deadline, after: ownArchiveWalked)
        await joined.reach()
        await pushEnabled
    }

    // Waits for the own archive, so it cannot use up the direct messages' time.
    private func rejoin(deadline: ContinuousClock.Instant, after ownArchiveWalked: CatchUpMark) async {
        while await !ownArchiveWalked.reached {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return }
        }
        await BackgroundSession.joinRooms(account: account, client: client, encryption: encryption, store: store,
                                          within: readSyncTimeout(until: deadline, now: .now))
    }

    func walk(progress: @escaping @Sendable (ArchiveSyncProgress) async -> Void,
              ownArchiveWalked: @escaping @Sendable (_ complete: Bool, _ rooms: Int) async throws -> Void) async throws {
        let synchronizer = ArchiveSynchronizer(store: store)
        var operations = synchronizer.productionOperations(account: account, client: client, encryption: encryption, progress: progress)
        operations.ownArchiveWalked = ownArchiveWalked
        operations.admissions = .reported(by: client, until: joined)
        try await synchronizer.synchronize(account: account, operations: operations)
        // A failure stays pending in the state.
        try? await encryption.flushBundlePublications(account: account, transport: client)
    }
}

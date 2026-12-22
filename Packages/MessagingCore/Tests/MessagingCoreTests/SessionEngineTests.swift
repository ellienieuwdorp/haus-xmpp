import Foundation
import MessageStore
import OMEMO
import Testing
import XMPPProtocol
@testable import MessagingCore

@MainActor struct SessionEngineTests {
    private final class Recorder: SessionEngineDelegate {
        var resets = 0
        var wantsTransport = true
        func sessionEngineDidReset() { resets += 1 }
        var afterReady = 0
        func outboxStartedAtReady(account: String, client: XMPPClient, token: UUID) { afterReady += 1 }
        var failedSteps: [String] = []
        func setupFailed(step: String, detail: String) { failedSteps.append(step) }
    }

    private func engine(_ recorder: Recorder) throws -> SessionEngine {
        let suite = "SessionEngineTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let engine = SessionEngine(profiles: ServerProfileMemory(defaults: defaults))
        engine.delegate = recorder
        return engine
    }

    private let storeURL = FileManager.default.temporaryDirectory.appending(path: "engine-\(UUID()).sqlite")

    private func connection(_ engine: SessionEngine) throws -> SessionEngine.Connection {
        let store = try MessageStore(url: storeURL)
        let encryption = OMEMOService(store: store, protection: try StateProtection(key: Data(repeating: 7, count: 32)))
        return SessionEngine.Connection(account: "alice@localhost", client: XMPPClient(), encryption: encryption, store: store, token: engine.generation)
    }

    private func close(_ connection: SessionEngine.Connection) async throws {
        try await connection.store.close()
        try? FileManager.default.removeItem(at: storeURL)
    }

    @Test func aResetInvalidatesTheGenerationAndClearsWhatTheConnectionShowed() throws {
        let recorder = Recorder()
        let engine = try engine(recorder)
        engine.isReady = true
        engine.archiveWalkFinished = true
        let token = engine.generation
        #expect(engine.resetConnection() == nil)
        #expect(engine.generation != token)
        #expect(!engine.isReady && !engine.archiveWalkFinished)
        #expect(recorder.resets == 1)
    }

    @Test func theEndOfTheWalkAsksForAnOutboxPass() async throws {
        let recorder = Recorder()
        let engine = try engine(recorder)
        let connection = try connection(engine)
        engine.catchingUp(CatchUpProgress(archive: nil, pages: 1, messages: 1), connection)
        #expect(!engine.outboxRequested)
        engine.catchingUp(nil, connection)
        // Without the lease the request waits for the next ready connection, as any other does.
        #expect(engine.outboxRequested)
        try await close(connection)
    }

    @Test func aReturnedMessageAsksForAPassWhenItsNextTryIsDue() async throws {
        let recorder = Recorder(), clock = TestClock()
        let engine = try engine(recorder), connection = try connection(engine), store = connection.store
        engine.clock = EngineClock(clock)
        engine.wallClock = { clock.date }
        engine.account = connection.account
        engine.store = store
        try await store.acquireTransportOwnership()
        let account = connection.account, peer = "bob@localhost"
        try await store.upsertChat(accountID: account, chatID: peer, title: "Bob")
        try await store.saveEncryptionState(accountID: account, expectedRevision: nil, data: Data([0]))
        try await store.enqueueOutgoing(StoredMessage(id: "m", accountID: account, chatID: peer, senderID: account, body: "Hi", isOutgoing: true))
        try await store.sealQueuedOutgoing(accountID: account, messageID: "m", profile: "modern", expectedRevision: 1, state: Data([1]),
                                           wire: Data([1]), authenticateWireID: true)
        try await store.finishOutgoingSubmission(#require(await store.claimNextOutgoing(accountID: account, messageIDs: ["m"])))
        let refusal = XMPPMessageError(id: "m", from: peer, condition: "resource-constraint", type: "wait")
        #expect(try await connection.encryption.rejectOutgoing(account: account, error: refusal, now: clock.date)?.isRetried == true)
        await engine.scheduleRetry()
        try await clock.sleeper(until: .seconds(15))
        #expect(!engine.outboxRequested)
        clock.advance(by: .seconds(15))
        await engine.retryTimer?.value
        #expect(engine.outboxRequested)
        try await close(connection)
    }

    @Test func aMessageWaitingForKeysIsTriedAgainAndOneWaitingForADecisionIsNot() async throws {
        let recorder = Recorder(), clock = TestClock()
        let engine = try engine(recorder), connection = try connection(engine)
        engine.clock = EngineClock(clock)
        engine.store = connection.store
        func passHolds(forTrust: Set<String>) { _ = engine.notingHolds(.init(hold: { _ in forTrust }), token: engine.generation).hold(["bob@localhost": ""]) }
        passHolds(forTrust: ["bob@localhost"])
        await engine.scheduleRetry()
        engine.retryHeldMessages()
        #expect(engine.retryTimer == nil && !engine.outboxRequested)
        passHolds(forTrust: [])
        await engine.scheduleRetry()
        try await clock.sleeper(until: SessionEngine.holdRetryDelay)
        clock.advance(by: SessionEngine.holdRetryDelay)
        await engine.retryTimer?.value
        #expect(engine.outboxRequested)
        try await close(connection)
    }

    @Test func anAdmittedRoomIsCaughtUpOnceTheArchiveQueryIsFree() async throws {
        let recorder = Recorder()
        let engine = try engine(recorder)
        let url = FileManager.default.temporaryDirectory.appending(path: "room-catch-up-\(UUID()).sqlite")
        let store = try MessageStore(url: url)
        engine.store = store
        engine.encryption = OMEMOService(store: store, protection: try StateProtection(key: Data(repeating: 7, count: 32)))
        engine.attach(XMPPClient())
        engine.hasTransportOwnership = true
        engine.admittedRooms = ["room@rooms.localhost"]
        engine.startRoomCatchUp()
        #expect(engine.backfillTask == nil, "the connection's own walk holds the query")
        engine.archiveWalkFinished = true
        engine.joinBoundaryQueries = 1
        engine.startRoomCatchUp()
        #expect(engine.backfillTask == nil, "a join boundary holds the query")
        engine.joinBoundaryQueries = 0
        let catchUp = try #require(engine.backfillTask)
        #expect(engine.admittedRooms.isEmpty)
        await catchUp.value
        #expect(engine.backfillTask == nil)
        try await store.close()
        try? FileManager.default.removeItem(at: url)
    }

    @Test func aBackgroundRequestStartsNoOutboxPassAndKeepsTheRequest() throws {
        let recorder = Recorder()
        let engine = try engine(recorder)
        engine.hasTransportOwnership = true
        engine.isReady = true
        recorder.wantsTransport = false
        engine.backgroundRequested()
        engine.startOutbox()
        #expect(engine.quiescing)
        #expect(engine.drainTask == nil)
        #expect(engine.outboxRequested && !engine.outboxIdle)
    }

    @Test func enteringTheBackgroundWaitsForOutsideCryptoWorkBeforeItReturns() async throws {
        let recorder = Recorder()
        let engine = try engine(recorder)
        engine.activeOperations = 1
        let stopped = Task { await engine.enterBackground() }
        for _ in 0..<20 { await Task.yield() }
        #expect(engine.quiescing, "still joining the operation")
        engine.activeOperations = 0
        _ = await stopped.value
        #expect(engine.quiescing, "refused until the foreground")
        #expect(engine.backgroundPhase == .background)
        #expect(recorder.resets == 1)
        #expect(!engine.resumeForeground(), "no stream was kept")
        #expect(!engine.quiescing)
    }

    @Test func unpublishedKeysSendNothingHoldNoGraceAndOweTheReadyWork() async throws {
        let recorder = Recorder()
        let engine = try engine(recorder), connection = try connection(engine)
        engine.account = connection.account
        engine.attach(connection.client)
        engine.hasTransportOwnership = true
        engine.streamOnline = true
        await engine.apply(.degraded(step: ConnectionSetup.keysStep, detail: "timedOut"), connection)
        engine.startOutbox()
        #expect(!engine.isReady && engine.drainTask == nil)
        #expect(await !engine.flushOutbox(within: .seconds(60)))
        await engine.apply(.ready, connection)
        #expect(engine.isReady && recorder.afterReady == 1)
        // Without a failure the rejoin step runs that work.
        await engine.apply(.ready, connection)
        #expect(recorder.afterReady == 1)

        await engine.apply(.degraded(step: ConnectionSetup.keysStep, detail: "timedOut"), connection)
        engine.backgroundRequested(grace: true)
        #expect(await engine.enterBackground(release: { true }).grace == .noSession)
        try await close(connection)
    }

    // Accepted while the keys were unpublished, after setup's own retry: nothing else tries what the request held.
    @Test func latePublishedKeysTryAcceptedMessagesAgain() async throws {
        let recorder = Recorder()
        let engine = try engine(recorder), connection = try connection(engine)
        let (account, stranger) = (connection.account, "carol@localhost")
        try await connection.store.acquireTransportOwnership()
        try await connection.encryption.initialize(account: account, transport: NullTransport(account: account))
        let envelope = try await unknownSenderEnvelopes(account: account, encryption: connection.encryption).direct
        let message = XMPPEncryptedMessage(id: "held", from: stranger + "/x", to: account, originID: nil, envelope: envelope, hasFallbackBody: true)
        _ = try? await connection.encryption.receive(account: account, message: message, transport: NullTransport(account: account))
        #expect(try await connection.store.pendingEncryptedIncoming(accountID: account).map(\.reason) == [.trustPending])
        engine.account = account
        engine.attach(connection.client)
        await engine.apply(.degraded(step: ConnectionSetup.keysStep, detail: "timedOut"), connection)
        try await connection.store.acceptRequests(accountID: account, chatIDs: [stranger])
        await engine.apply(.ready, connection)
        // Tried: without a connection it now waits for keys instead.
        #expect(try await connection.store.pendingEncryptedIncoming(accountID: account).map(\.reason) == [.keysPending])
        try await close(connection)
    }

    @Test func sessionsAreRepairedOnlyInFrontAndAfterTheArchiveWalk() async throws {
        let recorder = Recorder()
        let engine = try engine(recorder), connection = try connection(engine)
        engine.encryption = connection.encryption
        engine.attach(connection.client)
        engine.hasTransportOwnership = true
        engine.isReady = true
        engine.startRepairs()
        #expect(engine.repairTask == nil, "the walk still runs")
        engine.archiveWalkFinished = true
        engine.startRepairs()
        let repairs = try #require(engine.repairTask)
        #expect(engine.outboxIdle, "sending never waits for it")
        engine.backgroundRequested(grace: true)
        #expect(repairs.isCancelled)
        await repairs.value
        engine.startRepairs()
        #expect(engine.repairTask == nil)
        try await close(connection)
    }

    @Test func aLaterCatchUpNeverSharesTheArchiveQuery() async throws {
        let recorder = Recorder()
        let engine = try engine(recorder), connection = try connection(engine)
        #expect(try await !engine.catchUpAgain(connection), "the first walk still runs")
        engine.archiveWalkFinished = true
        engine.joinBoundaryQueries = 1
        #expect(try await !engine.catchUpAgain(connection))
        engine.joinBoundaryQueries = 0
        // Free, so it asks, on a client that is not connected.
        await #expect(throws: (any Error).self) { try await engine.catchUpAgain(connection) }
        #expect(!engine.archiveWalkFinished, "the query stays taken until the stream's end resets it")
        try await close(connection)
    }

    @Test func anAccountScopeOutlivesAReconnectButNeitherASignOutNorASwitch() throws {
        let recorder = Recorder()
        let engine = try engine(recorder)
        engine.account = "alice@localhost"
        let first = engine.accountScope
        engine.resetConnection()
        try first.check()
        let signingOut = engine.endAccountSession()
        #expect(throws: AccountScope.Failure.superseded) { try first.check() }
        try signingOut.check()
        #expect(!engine.accountScope.isCurrent, "nothing new starts for an account that is signing out")
        engine.accountSelected()
        #expect(engine.accountScope.isCurrent)
        #expect(!signingOut.isCurrent && !first.isCurrent, "the same account again is another session")
        let second = engine.accountScope
        engine.account = "bob@localhost"
        #expect(!second.isCurrent)
    }

    @Test func aNewAccountWhoseKeysCannotBePublishedGoesOnWithSetup() async throws {
        let recorder = Recorder()
        let engine = try engine(recorder), connection = try connection(engine)
        engine.account = connection.account
        engine.store = connection.store
        engine.encryption = connection.encryption
        engine.attach(connection.client)
        await engine.handle(.state(.online(jid: "alice@localhost/test")), token: engine.generation)
        #expect(engine.setupTask != nil && recorder.failedSteps.isEmpty)
        let setup = engine.setupTask
        engine.resetConnection()
        await setup?.value
        try await close(connection)
    }
}

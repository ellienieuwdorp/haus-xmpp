import XCTest
import MessagingCore
import XMPPProtocol
import MessageStore
import OMEMO
@testable import HausXMPP

final class SessionStateTests: XCTestCase {
    @MainActor func testAnInvalidAddressIsToldOnTheSignInPageWithoutAnAlert() async {
        let model = AppModel()
        let connected = await model.connect(username: "name@-", password: "secret")
        XCTAssertFalse(connected)
        XCTAssertEqual(model.signInProblem?.text, "Enter an address such as name@example.org.")
        XCTAssertNil(model.error)
    }

    // Falling back to older encryption undoes everything that waited at once.
    @MainActor func testOneAlertTellsOfEverythingAPassUndid() {
        let model = AppModel(), older = MessageStore.olderEncryptionRejection
        func reaction(_ chat: String) -> RejectedOutgoing { .init(chatID: chat, messageID: nil, rejection: older, isWithdrawnReaction: true) }
        let unsend = RejectedOutgoing(chatID: "bob@localhost", messageID: nil, rejection: older, revision: .init(body: nil, rejection: older))
        let hooks = model.outboxHooks(token: model.generation)
        hooks.failed?([])
        XCTAssertNil(model.error)
        hooks.failed?([reaction("bob@localhost")])
        XCTAssertEqual(model.error, "Your reaction in the chat with bob wasn't sent. "
            + "This chat now uses older encryption, where servers could see it.")
        hooks.failed?([reaction("bob@localhost"), unsend, reaction("alex@localhost")])
        XCTAssertEqual(model.error, "1 unsend and 2 reactions in your chats with alex and bob weren’t sent. "
            + "This chat now uses older encryption, where servers could see it. What you can retry is marked in the chat.")
    }

    // Only a signed-out app offers sign-in, samples and a restore, so a refused first sign-in leaves no account selected.
    @MainActor func testARefusedFirstSignInLeavesNoAccountSelected() async throws {
        let model = AppModel(), saved = model.preferences.string(forKey: "lastAccount")
        let account = "refused-\(UUID().uuidString.lowercased())@localhost"
        model.preferences.set(account, forKey: "lastAccount")
        await model.prepare()
        let store = try XCTUnwrap(model.store)
        addTeardownBlock { @MainActor in
            model.preferences.set(saved, forKey: "lastAccount")
            try await store.eraseLocalAccount(accountID: account)
        }
        XCTAssertEqual(model.accountID, account)
        try await store.upsertChat(accountID: account, chatID: "alex@localhost", title: "Alex")
        let forgotUsed = await model.forgetUnusedAccount(account)
        XCTAssertFalse(forgotUsed, "an account with data here stays")
        XCTAssertEqual(model.accountID, account)
        try await store.eraseLocalAccount(accountID: account)
        let forgotUnused = await model.forgetUnusedAccount(account)
        XCTAssertTrue(forgotUnused)
        XCTAssertEqual(model.accountID, "")
    }

    @MainActor func testARefusedDowngradeKeepsTheAccountSignedInAndRetrying() async throws {
        let model = try await unreachableAccount()
        _ = await model.signInFailed(XMPPClientError.authenticationDowngrade, account: model.accountID, manual: false, token: UUID())
        XCTAssertFalse(model.signInPaused, "an attempt that a sign-out or another one replaced")
        await refuse(model, XMPPClientError.authenticationDowngrade)
        XCTAssertTrue(model.showsSignInPaused)
        XCTAssertFalse(model.signInRequested, "nothing asks for the password")
        XCTAssertTrue(model.wantsConnection, "the app keeps trying")
        XCTAssertFalse(model.expectsConnection, "the extension shows what is pushed meanwhile")

        // The spinner marks real attempts. Try Again does not wait for the backoff, and a retry that fails in another way
        // leaves the card up.
        await until(model) { $0.session.isConnectable && !$0.isSettlingConnection }
        for _ in 0..<10 { model.reconnection.attemptStarted() }
        model.connectionChanged(.disconnected(nil))
        XCTAssertGreaterThanOrEqual(model.reconnection.nextDelay(), .seconds(60))
        model.networkBecameReachable()
        XCTAssertEqual(model.reconnection.attempt, 0)
        await until(model) { $0.session.isConnecting && $0.isSettlingConnection }
        XCTAssertTrue(model.showsSignInPaused)
        await until(model) { $0.session.isConnectable }
        XCTAssertTrue(model.showsSignInPaused)

        await refuse(model, XMPPClientError.authenticationFailed)
        XCTAssertFalse(model.showsSignInPaused)
        XCTAssertTrue(model.signInRequested, "a refused password is asked for")
        XCTAssertFalse(model.wantsConnection)
    }

    @MainActor func testDisconnectingAndSigningOutTakeThePausedCardAway() async throws {
        let model = try await unreachableAccount()
        await refuse(model, XMPPClientError.authenticationDowngrade)
        await model.disconnect()
        XCTAssertFalse(model.showsSignInPaused, "nothing keeps trying")
        model.reconnect()
        XCTAssertTrue(model.showsSignInPaused)
        await model.signOut()
        XCTAssertFalse(model.showsSignInPaused)
    }

    @MainActor private func refuse(_ model: AppModel, _ error: XMPPClientError) async {
        _ = await model.signInFailed(error, account: model.accountID, manual: false, token: model.generation)
    }

    @MainActor private func until(_ model: AppModel, _ condition: @escaping @MainActor (AppModel) -> Bool) async {
        let met = expectation(description: "the session gets there")
        let watch = Task {
            for await reached in Observations({ condition(model) }) where reached { return met.fulfill() }
        }
        await fulfillment(of: [met], timeout: 30)
        watch.cancel()
    }

    // Signed in with data here, on a server nothing listens at.
    @MainActor private func unreachableAccount() async throws -> AppModel {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try MessageStore(url: directory.appending(path: "messages.sqlite")), model = AppModel()
        model.store = store
        model.engine.encryption = OMEMOService(store: store, protection: try StateProtection(key: Data(repeating: 7, count: 32)))
        model.engine.outboxSender = OutboxSender(store: store)
        addTeardownBlock { @MainActor in
            await model.signOut()
            try await store.close()
            try FileManager.default.removeItem(at: directory)
        }
        try await store.upsertChat(accountID: "alice@example.org", chatID: "bob@example.org", title: "Bob")
        let connected = await model.connect(username: "alice@example.org", password: "synthetic",
                                            server: XMPPEndpoint(host: "127.0.0.1", port: 1, security: .directTLS))
        XCTAssertFalse(connected)
        XCTAssertTrue(model.wantsConnection)
        return model
    }

    func testReconnectDelayIsImmediateThenDoublesAndCapsAtAMinute() {
        XCTAssertEqual(ReconnectPolicy.delay(attempt: 0), .zero)
        for attempt in 1...12 {
            let expected = min(60.0, pow(2.0, Double(attempt - 1)))
            let delay = ReconnectPolicy.delay(attempt: attempt)
            let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
            XCTAssertGreaterThanOrEqual(seconds, expected, "attempt \(attempt)")
            XCTAssertLessThanOrEqual(seconds, expected * 1.25 + 0.001, "attempt \(attempt)")
        }
    }

    // A server that drops every stream right after login must not be retried at once and alerted on every cycle. A quiet
    // account settles its setup within a second, so a settled setup alone is not enough either.
    func testOnlyASettledSetupThatStayedUpForgivesEarlierFailures() {
        var policy = ReconnectPolicy()
        let start = ContinuousClock.now
        var delays: [Duration] = []
        for cycle in 0..<4 {
            delays.append(policy.nextDelay())
            policy.attemptStarted()
            let online = start + .seconds(cycle * 10)
            policy.online(at: online)
            for event in [ConnectionSetup.Event.step("carbons"), .ready, .catchingUp(nil), .settled] { policy.observe(event) }
            policy.ended(at: online + .seconds(1))
        }
        XCTAssertEqual(delays.first, .zero)
        XCTAssertGreaterThanOrEqual(delays[1], .seconds(1))
        XCTAssertGreaterThanOrEqual(delays[3], .seconds(4))
        XCTAssertTrue(policy.shouldAlert("malformedResponse"))
        XCTAssertFalse(policy.shouldAlert("malformedResponse"), "the same failure alerts once")
        XCTAssertTrue(policy.shouldAlert("timedOut"), "a different one is news")

        // Returning to the app retries at once, but the repeated failure stays quiet.
        policy.retryNow()
        XCTAssertEqual(policy.nextDelay(), .zero)
        XCTAssertFalse(policy.shouldAlert("timedOut"))

        // A connection that stays up but never settles (a walk still running) forgives nothing.
        policy.attemptStarted()
        policy.online(at: start + .seconds(100))
        policy.ended(at: start + .seconds(300))
        XCTAssertGreaterThanOrEqual(policy.nextDelay(), .seconds(1))

        // Settled and up for a minute: healthy, even while still connected when the next failure comes.
        policy.online(at: start + .seconds(400))
        policy.observe(.settled)
        XCTAssertTrue(policy.shouldAlert("timedOut", at: start + .seconds(400) + ReconnectPolicy.stableUptime), "the failure is new again")
        policy.ended(at: start + .seconds(500))
        XCTAssertEqual(policy.nextDelay(), .zero)
    }

    // Two installs sharing a resource end each other's session; whichever reconnects on its own restarts the loop.
    func testAConflictWaitsForTheUserAndABusyServerIsLeftAlone() {
        var policy = ReconnectPolicy()
        policy.refused(XMPPStreamError(.conflict))
        policy.ended()
        policy.retryNow()
        XCTAssertTrue(policy.awaitsUser, "a new network path is not the user")
        policy.userReturned()
        XCTAssertFalse(policy.awaitsUser)

        policy.refused(XMPPStreamError(.hostUnknown))
        policy.retryNow()
        XCTAssertFalse(policy.awaitsUser)
        XCTAssertTrue(policy.isPaused)
        XCTAssertGreaterThan(policy.nextDelay(), .seconds(1), "a new network path does not shorten the server's pause")
        policy.online()
        XCTAssertEqual(policy.nextDelay(), .zero)
    }

    func testOnlyRejectedCredentialsStopAutomaticReconnection() {
        XCTAssertTrue(AppModel.isAuthenticationFailure(XMPPClientError.authenticationFailed))
        XCTAssertTrue(AppModel.isAuthenticationFailure(XMPPClientError.serverUnverified))
        XCTAssertTrue(AppModel.isAuthenticationFailure(XMPPClientError.authenticationUnavailable))
        // A server that cannot check the password at the moment is retried with backoff, not a password prompt.
        XCTAssertFalse(AppModel.isAuthenticationFailure(XMPPClientError.authenticationRetryable))
        // Refused before the password was sent, so it says nothing about the password.
        XCTAssertFalse(AppModel.isAuthenticationFailure(XMPPClientError.authenticationDowngrade))
        XCTAssertFalse(AppModel.isAuthenticationFailure(XMPPClientError.encryptionUnavailable))
        XCTAssertFalse(AppModel.isAuthenticationFailure(XMPPClientError.timedOut))
        XCTAssertFalse(AppModel.isAuthenticationFailure(XMPPClientError.connectionClosed))
        XCTAssertFalse(AppModel.isAuthenticationFailure(MessageStoreError.transportOwnedElsewhere))
        XCTAssertFalse(AppModel.isAuthenticationFailure(CancellationError()))
    }

    // Connectable would let a network change replace the live stream.
    func testReceivingStaysConnectedAndItsFailureAlertsOnceUntilTheKeysAreGood() {
        let state = SessionState.receiving
        XCTAssertTrue(state.isConnected && state.receives)
        XCTAssertFalse(state.isReady || state.isConnectable)
        var attention = EncryptionAttention()
        XCTAssertTrue(attention.keysFailed("timedOut"))
        XCTAssertFalse(attention.keysFailed("timedOut"))
        attention.keysPublished()
        XCTAssertTrue(attention.keysFailed("timedOut"))
    }
}

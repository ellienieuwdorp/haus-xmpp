import MessageStore
import MessagingCore
import Network
import OMEMO
import XCTest
import XMPPProtocol
@testable import HausXMPP

// A notification action connects on the app's own store, so the lease it took reads as held to the app too. Each test
// opens the app while an action launched in the background is still connecting.
@MainActor final class NotificationActionTransportTests: XCTestCase {
    private func eachActionInFlight(_ check: (ActionFixture, NotificationActionRequest.Kind) async throws -> Void) async throws {
        for kind in [NotificationActionRequest.Kind.reply("Synthetic"), .markRead] {
            let fixture = try await ActionFixture.start(self)
            try await check(fixture, kind)
            await fixture.remove()
        }
    }

    func testDisconnectEndsTheActionBeforeItReleasesTheLease() async throws {
        try await eachActionInFlight { fixture, kind in
            let action = try await fixture.act(kind)
            await fixture.model.disconnect()
            XCTAssertFalse(fixture.model.runsNotificationAction, "\(kind): the lease went while the action was connected")
            XCTAssertTrue(StorageLockProbe.transportLockIsFree(fixture.database))
            let outcome = await action.value, queued = try await fixture.queued()
            XCTAssertEqual(outcome, kind == .markRead ? .markedRead : .replyHeld)
            XCTAssertEqual(queued, kind == .markRead ? [] : ["Synthetic"], "\(kind)")
        }
    }

    func testSignOutEndsTheActionBeforeItReleasesTheLease() async throws {
        try await eachActionInFlight { fixture, kind in
            let action = try await fixture.act(kind)
            await fixture.model.signOut()
            XCTAssertFalse(fixture.model.runsNotificationAction, "\(kind): the lease went while the action was connected")
            XCTAssertTrue(StorageLockProbe.transportLockIsFree(fixture.database))
            let outcome = await action.value, queued = try await fixture.queued()
            XCTAssertEqual(outcome, kind == .markRead ? .markedRead : .replyHeld)
            XCTAssertEqual(queued, kind == .markRead ? [] : ["Synthetic"], "\(kind)")
        }
    }

    func testAManualConnectAndAnAccountSwitchWaitForTheAction() async throws {
        for username in [ActionFixture.account, "bob@example.org"] {
            try await eachActionInFlight { fixture, kind in
                // Once from a launch into the background, once from the background, where the return to the front is
                // queued behind the action.
                let returns = username == ActionFixture.account
                if returns {
                    fixture.model.applyLifecycle([.change(.away, activated: false)])
                    await fixture.model.lifecycleSettled()
                }
                let action = try await fixture.act(kind)
                if returns { fixture.model.applyLifecycle([.change(.inFront, activated: true)]) }
                let connected = fixture.server.connections(fixture.server.accepted + 1)
                let connecting = Task { await fixture.connect(username) }
                await fulfillment(of: [connected], timeout: 60)
                XCTAssertFalse(fixture.model.runsNotificationAction, "\(username) connected beside the action")
                await fixture.model.disconnect()
                _ = await connecting.value
                _ = await action.value
                let queued = try await fixture.queued()
                XCTAssertEqual(queued, kind == .markRead ? [] : ["Synthetic"], "\(username), \(kind)")
            }
        }
    }

    // Nothing waits for an action that never ends, and nothing takes the lease from under it.
    func testAnActionThatOutlastsTheDeadlineKeepsTheLeaseUntilItEnds() async throws {
        for signsOut in [false, true] {
            let fixture = try await ActionFixture.start(self), model = fixture.model, clock = ManualClock()
            model.engine.clock = EngineClock(clock)
            let action = try await fixture.act(.reply("Synthetic"), stuckOn: clock)
            let leaving = Task { if signsOut { await model.signOut() } else { await model.disconnect() } }
            for count in 1...2 {
                await fulfillment(of: [clock.sleeps(count)], timeout: 60)
                clock.advance(by: .seconds(10))
            }
            await leaving.value
            XCTAssertTrue(model.runsNotificationAction)
            XCTAssertFalse(StorageLockProbe.transportLockIsFree(fixture.database), "released under the action")
            clock.release()
            _ = await action.value
            XCTAssertTrue(StorageLockProbe.transportLockIsFree(fixture.database), "the action gives its lease back")
            let queued = try await fixture.queued()
            XCTAssertEqual(queued, signsOut ? [] : ["Synthetic"])
            await fixture.remove()
        }
    }
}

// A model with its own store, signed in and then disconnected, whose server accepts connections and never answers.
@MainActor private final class ActionFixture {
    static let account = "alice@example.org"
    let model: AppModel
    let store: MessageStore
    let database: URL
    let server: SilentServer
    private let incoming = StoredMessage(id: UUID().uuidString, accountID: account, chatID: "carol@example.org", senderID: "carol@example.org",
                                         body: "Synthetic", encryptionProfile: "modern")
    private let directory: URL

    static func start(_ test: XCTestCase) async throws -> ActionFixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let server = try SilentServer()
        await test.fulfillment(of: [server.ready], timeout: 60)
        let fixture = try ActionFixture(directory: directory, server: server)
        try await fixture.store.upsertChat(accountID: account, chatID: fixture.incoming.chatID, title: "Carol")
        try await fixture.store.insertMessage(fixture.incoming)
        let connected = server.connections(1)
        let connecting = Task { await fixture.connect(account) }
        await test.fulfillment(of: [connected], timeout: 60)
        await fixture.model.disconnect()
        _ = await connecting.value
        return fixture
    }

    private init(directory: URL, server: SilentServer) throws {
        self.directory = directory
        self.server = server
        database = directory.appending(path: "messages.sqlite")
        store = try MessageStore(url: database)
        model = AppModel()
        model.store = store
        model.engine.encryption = OMEMOService(store: store, protection: try StateProtection(key: Data(repeating: 7, count: 32)))
        model.engine.outboxSender = OutboxSender(store: store)
        let port = server.port
        model.notificationActions.conditions = NotificationActionConditions(isInBackground: { true }, credentials: {
            NotificationAccount(accountID: Self.account, host: "127.0.0.1", port: port, domain: "example.org", username: "alice",
                                password: "synthetic", push: nil)
        })
    }

    func connect(_ username: String) async -> Bool {
        await model.connect(username: username, password: "synthetic",
                            server: XMPPEndpoint(host: "127.0.0.1", port: server.port, security: .directTLS))
    }

    // Returns once the action holds the lease and its own connection reached the server.
    func act(_ kind: NotificationActionRequest.Kind, stuckOn clock: ManualClock? = nil) async throws -> Task<NotificationActionOutcome, Never> {
        let destination = try XCTUnwrap(NotificationDestination(accountID: Self.account, messageID: incoming.id))
        let request = NotificationActionRequest(destination: destination, kind: kind)
        let environment = ActionEnvironment(model: model, message: incoming, clock: clock), connected = server.connections(server.accepted + 1)
        let budget = NotificationActionBudget(start: .now, backgroundTimeRemaining: .infinity)
        let action = Task { await NotificationActionHandler.perform(request, budget: budget, in: environment) }
        await XCTWaiter().fulfillment(of: [connected], timeout: 60)
        XCTAssertTrue(model.runsNotificationAction)
        XCTAssertFalse(StorageLockProbe.transportLockIsFree(database), "the action holds the lease")
        return action
    }

    func queued() async throws -> [String] {
        try await store.messages(accountID: Self.account, chatID: incoming.chatID).filter { $0.transportState == .queued }.map(\.body)
    }

    func remove() async {
        await model.signOut()
        server.stop()
        do { try await store.close(); try FileManager.default.removeItem(at: directory) } catch { XCTFail("\(error)") }
    }
}

// The model's own action, without what a test session refuses: the saved account and notifications.
@MainActor private final class ActionEnvironment: NotificationActionEnvironment {
    let model: AppModel
    let message: StoredMessage
    // The action gets stuck on it once its connection closed.
    let clock: ManualClock?

    init(model: AppModel, message: StoredMessage, clock: ManualClock?) { self.model = model; self.message = message; self.clock = clock }

    func authorizedNotificationAccount() -> String? { model.sessionAccount?.accountID }
    func resolveNotificationMessage(_ destination: NotificationDestination, account: String) -> StoredMessage? { message }
    func beginNotificationAction(account: String, chatID: String, budget: NotificationActionBudget) async -> Bool {
        await model.notificationActions.beginNotificationAction(account: account, chatID: chatID, budget: budget)
    }
    func markNotificationMessageRead(_ message: StoredMessage) async throws { try await model.notificationActions.markNotificationMessageRead(message) }
    func clearReadNotifications(for message: StoredMessage) async { await clock?.stuck() }
    func enqueueNotificationReply(_ text: String, to message: StoredMessage) async throws -> String {
        try await model.notificationActions.enqueueNotificationReply(text, to: message)
    }
    func deliverNotificationReply(_ messageID: String, account: String) async -> ReplyDelivery {
        await model.notificationActions.deliverNotificationReply(messageID, account: account)
    }
    func flushNotificationAction(account: String) async { await model.notificationActions.flushNotificationAction(account: account) }
    func reportNotificationReply(failed: Bool, for message: StoredMessage) {}
    func endNotificationAction() async { await model.notificationActions.endNotificationAction() }
}

// Accepts TCP connections and never answers, as a server behind a dead path: a TLS handshake with it never finishes.
@MainActor private final class SilentServer {
    let ready = XCTestExpectation(description: "the server listens")
    private let listener: NWListener
    private var sockets: [NWConnection] = []
    private var awaited: [(count: Int, expectation: XCTestExpectation)] = []
    var accepted: Int { sockets.count }
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [ready] in if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { [weak self] socket in MainActor.assumeIsolated { self?.accept(socket) } }
        listener.start(queue: .main)
    }

    private func accept(_ socket: NWConnection) {
        socket.start(queue: .main)
        sockets.append(socket)
        awaited.filter { $0.count <= accepted }.forEach { $0.expectation.fulfill() }
        awaited.removeAll { $0.count <= accepted }
    }

    // Fulfilled once `count` connections were accepted.
    func connections(_ count: Int) -> XCTestExpectation {
        let expectation = XCTestExpectation(description: "\(count) connections")
        if accepted >= count { expectation.fulfill() } else { awaited.append((count, expectation)) }
        return expectation
    }

    func stop() {
        listener.cancel()
        sockets.forEach { $0.cancel() }
    }
}

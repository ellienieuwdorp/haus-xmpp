import Foundation
import MessageStore
import Testing
import XMPPProtocol
@testable import MessagingCore

struct RejectedPasswordMemoryTests {
    private let account = "alice@localhost", group = "haus.xmpp.tests.rejected.\(UUID().uuidString)"

    // A separate instance of the App Group suite each time, as each process holds it.
    private func signIn(_ account: String? = nil, password: String = "saved", unattended: Bool = true, failing error: (any Error)? = nil) async throws {
        let memory = RejectedPasswordMemory(defaults: UserDefaults(suiteName: group)) { _ in "saved" }
        try await memory.signIn(account: account ?? self.account, password: password, unattended: unattended) { if let error { throw error } }
    }

    private func clean() { UserDefaults(suiteName: group)?.removePersistentDomain(forName: group) }

    @Test func onlyARefusedSavedPasswordStopsUnattendedSignIns() async throws {
        defer { clean() }
        let harmless: [any Error] = [XMPPClientError.authenticationRetryable, XMPPClientError.authenticationUnavailable,
                                     XMPPClientError.authenticationDowngrade, XMPPClientError.serverUnverified, XMPPClientError.timedOut,
                                     XMPPClientError.connectionClosed, URLError(.notConnectedToInternet), CancellationError()]
        for error in harmless {
            await #expect(throws: (any Error).self) { try await signIn(failing: error) }
            await #expect(throws: Never.self, "\(error)") { try await signIn() }
        }
        await #expect(throws: XMPPClientError.authenticationFailed) {
            try await signIn(password: "mistyped", unattended: false, failing: XMPPClientError.authenticationFailed)
        }
        try await signIn()

        await #expect(throws: XMPPClientError.authenticationFailed) { try await signIn(failing: XMPPClientError.authenticationFailed) }
        await #expect(throws: XMPPClientError.authenticationFailed) { try await signIn() }
        try await signIn("bob@localhost")
    }

    @Test func theAppsNextSignInClearsIt() async throws {
        defer { clean() }
        await #expect(throws: XMPPClientError.authenticationFailed) {
            try await signIn(unattended: false, failing: XMPPClientError.authenticationFailed)
        }
        await #expect(throws: XMPPClientError.authenticationFailed) { try await signIn() }
        try await signIn(password: "new", unattended: false)
        try await signIn()
    }

    @Test func aPushWhileThePasswordIsRefusedShowsTheFallbackWithoutConnecting() async throws {
        defer { clean() }
        let directory = FileManager.default.temporaryDirectory.appending(path: "rejected-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        let store = try MessageStore(url: url)
        try await store.acquireTransportOwnership()
        try await store.saveEncryptionState(accountID: account, expectedRevision: nil, data: Data([0]))
        try await store.close()
        await #expect(throws: XMPPClientError.authenticationFailed) { try await signIn(failing: XMPPClientError.authenticationFailed) }
        // Nothing listens on port 1: an attempt to connect ends with another error.
        let refused = BackgroundAccount(route: .fixed(XMPPEndpoint(host: "127.0.0.1", port: 1, security: .directTLS)), domain: "localhost",
                                        username: "alice", password: "saved",
                                        rejectedPasswords: RejectedPasswordMemory(defaults: UserDefaults(suiteName: group)))
        do {
            try await BackgroundSynchronizer().synchronize(databaseURL: url, wrappingKey: Data(repeating: 1, count: 32), account: refused)
            Issue.record("a refused password was used")
        } catch {
            #expect(error as? XMPPClientError == .authenticationFailed)
            #expect(!NotificationRunOutcome.ended(by: error, progress: NotificationRunProgress()).suppressesRemoteAlert)
        }
    }
}

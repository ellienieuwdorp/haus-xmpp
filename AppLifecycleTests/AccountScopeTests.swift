import MessageStore
import MessagingCore
import os
import UniformTypeIdentifiers
import XCTest
@testable import HausXMPP

// Stands in for one `await` of the code under test: `reached` is fulfilled once that code gets there, and it goes on
// with the value the test resumes it with.
@MainActor final class Suspended<Value: Sendable> {
    let reached = XCTestExpectation(description: "The code under test is suspended")
    private var continuation: CheckedContinuation<Value, Never>?

    func callAsFunction() async -> Value {
        await withCheckedContinuation {
            continuation = $0
            reached.fulfill()
        }
    }

    func resume(returning value: Value) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

@MainActor final class AccountScopeTests: XCTestCase {
    func testASignOutStillFinishingLeavesTheAccountSelectedMeanwhile() async {
        let model = AppModel(), lastAccount = model.preferences.string(forKey: "lastAccount")
        defer { model.preferences.set(lastAccount, forKey: "lastAccount") }
        let connectionWork = Suspended<Void>()
        model.engine.backfillTask = Task { await connectionWork() }
        await fulfillment(of: [connectionWork.reached], timeout: 10)
        // Runs until it waits for the connection's work.
        let signOut = Task.immediate { await model.signOut() }
        model.engine.backfillTask = nil
        await model.loadDemo()
        connectionWork.resume(returning: ())
        await signOut.value
        XCTAssertEqual(model.accountID, DemoSamples.account)
        XCTAssertEqual(model.preferences.string(forKey: "lastAccount"), DemoSamples.account)
    }

    func testAShareQueuesNothingForAnAccountThatSignsOutAfterSend() async throws {
        let account = NotificationAccount(accountID: "alice@localhost", host: "localhost", port: 5223, domain: "localhost",
                                          username: "alice", password: "synthetic", push: nil)
        let group = FileManager.default.temporaryDirectory.appending(path: "share-sign-out-\(UUID())", directoryHint: .isDirectory)
        let root = group.appending(path: "Messaging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let app = try MessageStore(url: root.appending(path: "messages.sqlite"))
        try await app.upsertChat(accountID: account.accountID, chatID: "bob@localhost", title: "Bob")
        let signedIn = OSAllocatedUnfairLock<NotificationAccount?>(initialState: account)
        let model = ShareModel(sources: .init(directory: { root }, account: { signedIn.withLock { $0 } },
                                              encryptionKey: { Data(repeating: 7, count: 32) }))
        addTeardownBlock { @MainActor in
            try? await app.close()
            try? FileManager.default.removeItem(at: group)
        }
        await model.load(providers: [NSItemProvider(item: "Look at this" as NSString, typeIdentifier: UTType.plainText.identifier)],
                         suggestedConversation: nil)
        model.toggle(try XCTUnwrap(model.chats.first))
        model.send()
        XCTAssertEqual(model.phase, .sending, "still signed in when Send was pressed")
        signedIn.withLock { $0 = nil }
        await model.close()
        let queued = try await app.queuedOutgoing(accountID: account.accountID)
        XCTAssertTrue(queued.isEmpty)
        XCTAssertEqual(model.phase, .unavailable("This account was signed out of Haus XMPP, so nothing was shared."))
    }
}

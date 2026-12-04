import MessageStore
import MessagingCore
import UniformTypeIdentifiers
import XCTest
@testable import HausXMPP

// From the sheet opening to the moment something is queued, on a store of its own.
@MainActor final class ShareFlowTests: XCTestCase {
    private let account = NotificationAccount(accountID: "alice@localhost", host: "localhost", port: 5223, domain: "localhost",
                                              username: "alice", password: "synthetic", push: nil)

    private func open(_ items: [NSItemProvider], suggesting chat: String? = nil) async throws -> (model: ShareModel, store: MessageStore) {
        let group = FileManager.default.temporaryDirectory.appending(path: "share-flow-\(UUID())", directoryHint: .isDirectory)
        let root = group.appending(path: "Messaging", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try MessageStore(url: root.appending(path: "messages.sqlite"))
        try await store.upsertChat(accountID: account.accountID, chatID: "bob@localhost", title: "Bob")
        let account = account
        let model = ShareModel(sources: .init(directory: { root }, account: { account }, encryptionKey: { Data(repeating: 7, count: 32) }))
        addTeardownBlock { @MainActor in
            await model.close()
            try? await store.close()
            try? FileManager.default.removeItem(at: group)
        }
        await model.load(providers: items, suggestedConversation: chat.map { NotificationIdentity.thread(accountID: account.accountID, chatID: $0) })
        return (model, store)
    }

    private func text(_ value: String) -> NSItemProvider { NSItemProvider(item: value as NSString, typeIdentifier: UTType.plainText.identifier) }

    func testASuggestedChatSkipsThePickerAndAnUnknownOneShowsIt() async throws {
        let (known, _) = try await open([text("Hi")], suggesting: "bob@localhost")
        XCTAssertTrue(known.opensSuggestion)
        XCTAssertEqual(known.selection, ["bob@localhost"])
        let (unknown, _) = try await open([text("Hi")], suggesting: "gone@localhost")
        XCTAssertFalse(unknown.opensSuggestion)
        XCTAssertEqual(unknown.selection, [])
    }

    func testOneRefusedFileQueuesNothingAndSendCanBePressedAgain() async throws {
        let (model, store) = try await open([text("Caption")], suggesting: "bob@localhost")
        let photo = PreparedAttachment(data: Data([1]), name: "photo.jpg", mediaType: "image/jpeg", width: 1, height: 1)
        let long = UUID()
        let refusal = await model.submit([.init(id: UUID()) { photo }, .init(id: long) { throw AttachmentPreparer.Failure.tooLong(seconds: 9) }],
                                         text: "Caption").value
        XCTAssertEqual(refusal, .tooLong(item: long, seconds: 9))
        let queued = try await store.queuedOutgoing(accountID: account.accountID)
        XCTAssertTrue(queued.isEmpty)
        XCTAssertEqual(model.phase, .ready)
    }

    func testCancellingWhileFilesArePreparedQueuesNothing() async throws {
        let (model, store) = try await open([text("Caption")], suggesting: "bob@localhost")
        let started = expectation(description: "preparing")
        let (endless, reading) = AsyncStream.makeStream(of: Void.self)
        defer { reading.finish() }
        let sending = model.submit([.init(id: UUID()) {
            started.fulfill()
            // Ends early only because its task is cancelled.
            for await _ in endless { XCTFail("nothing is sent here") }
            throw CancellationError()
        }], text: "Caption")
        await fulfillment(of: [started], timeout: 10)
        model.stopPreparing()
        let refusal = await sending.value
        XCTAssertEqual(refusal, .cancelled)
        let queued = try await store.queuedOutgoing(accountID: account.accountID)
        XCTAssertTrue(queued.isEmpty)
        XCTAssertEqual(model.phase, .ready)
    }
}

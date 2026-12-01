import Foundation
import MessageStore
import OMEMO
import Testing
import XMPPProtocol
@testable import MessagingCore

private func temporaryStore() throws -> (MessageStore, URL) {
    let directory = FileManager.default.temporaryDirectory.appending(path: "share-\(UUID())", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return (try MessageStore(url: directory.appending(path: "messages.sqlite")), directory)
}

private let account = BackgroundAccount(route: .fixed(XMPPEndpoint(host: "localhost", port: 5223, security: .directTLS)),
                                        domain: "localhost", username: "alice", password: "private")

struct ShareSessionTests {
    @Test func theLeaseIsWaitedForBoundedAndNeverTakenFromItsOwner() async throws {
        let (store, directory) = try temporaryStore()
        let url = directory.appending(path: "messages.sqlite")
        // Another process's store on the same file holds the lease (the app, or the notification extension).
        let owner = try MessageStore(url: url, schema: .currentOnly)
        try await owner.acquireTransportOwnership()
        let encryption = OMEMOService(store: store, protection: try StateProtection(key: Data(repeating: 7, count: 32)))
        let session = ShareSession(store: store, encryption: encryption, files: AttachmentFiles(directory: directory, account: account.accountID),
                                   account: account, uploadService: nil)
        let clock = TestClock()
        #expect(try await clock.run { await session.acquireLease(waitingUpTo: .milliseconds(600), clock: clock) } == false)
        // Rounds at 0 and 250 ms; a third would end past the limit.
        #expect(clock.elapsed == .milliseconds(500))
        // The owner still holds it: nothing was stolen or expired.
        await #expect(throws: MessageStoreError.transportOwnedElsewhere) { try await store.acquireTransportOwnership() }
        // Freed during the wait, it is taken.
        let freed = Task { await session.acquireLease(waitingUpTo: .seconds(3), clock: clock) }
        try await clock.sleepers(1)
        clock.advance(by: .milliseconds(250))
        try await clock.sleepers(1)
        try await owner.releaseTransportOwnership()
        clock.advance(by: .milliseconds(250))
        #expect(try await bounded { await freed.value })
        await #expect(throws: MessageStoreError.transportOwnedElsewhere) { try await owner.acquireTransportOwnership() }
        // Ending without a connection releases it, and a second end changes nothing.
        await session.end()
        await session.end()
        try await owner.acquireTransportOwnership()
        try await owner.releaseTransportOwnership()
        // An ended session never takes the lease again.
        #expect(await session.acquireLease(waitingUpTo: .zero) == false)
        try await owner.close()
        try await store.close()
        try FileManager.default.removeItem(at: directory)
    }

    @Test func releasingTheLeaseMarksAWriteInFlightUnconfirmed() async throws {
        let (store, directory) = try temporaryStore()
        try await store.upsertChat(accountID: account.accountID, chatID: "bob@localhost", title: "bob@localhost")
        try await OutgoingEnqueue.text("Hi", id: "m1", account: account.accountID, chatID: "bob@localhost", store: store)
        let encryption = OMEMOService(store: store, protection: try StateProtection(key: Data(repeating: 7, count: 32)))
        let session = ShareSession(store: store, encryption: encryption, files: AttachmentFiles(directory: directory, account: account.accountID),
                                   account: account, uploadService: nil)
        #expect(await session.acquireLease(waitingUpTo: .zero))
        #expect(await session.states(["m1"]) == ["m1": .queued])
        // A claim stands for a stanza that may have been written when the extension goes away.
        _ = try #require(try await store.claimNextOutgoing(accountID: account.accountID))
        #expect(await session.states(["m1"]) == ["m1": .sending])
        await session.end()
        let message = try await store.message(accountID: account.accountID, messageID: "m1")
        #expect(message?.transportState == .unconfirmed)
        #expect(ShareItemState(message) == .sending)
        try await store.close()
        try FileManager.default.removeItem(at: directory)
    }

    // The app fails refused files; the extension only stops asking once the service refuses everything after them.
    @Test func aRefusingServiceStopsTheExtensionsUploads() {
        #expect(ShareSession.stopsUploads(after: XMPPUploadError.notAllowed))
        #expect(ShareSession.stopsUploads(after: XMPPUploadError.retry(after: Date(timeIntervalSince1970: 1_512_344_525))))
        #expect(!ShareSession.stopsUploads(after: XMPPUploadError.fileTooLarge(maximumFileSize: 1_000)))
        #expect(!ShareSession.stopsUploads(after: XMPPUploadError.fileTooLarge(maximumFileSize: nil)))
        #expect(!ShareSession.stopsUploads(after: XMPPIQError.stanza(condition: "internal-server-error")))
        #expect(!ShareSession.stopsUploads(after: XMPPClientError.timedOut))
    }

    @Test func onlyTheServersAcknowledgementReadsAsSent() {
        func message(_ state: OutgoingTransportState?) -> StoredMessage {
            var message = StoredMessage(id: "m", accountID: "a", chatID: "b", senderID: "a", body: "x", isOutgoing: true)
            message.transportState = state
            return message
        }
        #expect(ShareItemState(message(.queued)) == .queued)
        #expect(ShareItemState(message(.submitting)) == .sending)
        #expect(ShareItemState(message(.unconfirmed)) == .sending)
        #expect(ShareItemState(message(.serverAccepted)) == .sent)
        #expect(ShareItemState(message(.failed)) == .failed)
        #expect(ShareItemState(nil) == .queued)
        // A note to self kept on this device is finished, not waiting to be sent.
        var kept = StoredMessage(id: "n", accountID: "a", chatID: "a", senderID: "a", body: "x", isOutgoing: true)
        kept.encryptionProfile = StoredMessage.keptOnThisDevice
        #expect(ShareItemState(kept) == .sent)
    }
}

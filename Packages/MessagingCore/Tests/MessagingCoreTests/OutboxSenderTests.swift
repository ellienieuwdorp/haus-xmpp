import Foundation
import Testing
import MessageStore
import XMPPProtocol
@testable import MessagingCore

private actor Recorder {
    var ids: [String] = []
    func record(_ id: String) { ids.append(id) }
}
private enum Simulated: Error { case lostSocket }

struct OutboxSenderTests {
    private func fixture() async throws -> (MessageStore, URL) {
        let url = FileManager.default.temporaryDirectory.appending(path: "sender-\(UUID()).sqlite")
        let store = try MessageStore(url: url)
        try await store.acquireTransportOwnership()
        try await store.upsertChat(accountID: "alice", chatID: "bob", title: "Bob")
        try await store.enqueueOutgoing(StoredMessage(id: "wire-1", accountID: "alice", chatID: "bob",
                                                      senderID: "alice", body: "Hello", isOutgoing: true))
        return (store, url)
    }

    @Test func persistsBeforeTransportAndDoesNotReplayUnconfirmed() async throws {
        let (store, _) = try await fixture()
        let sender = OutboxSender(store: store)
        let recorder = Recorder()
        try await sender.drain(accountID: "alice") { message in
            let saved = try await store.messages(accountID: "alice", chatID: "bob")
            #expect(saved.count == 1)
            #expect(saved.first?.transportState == .submitting)
            #expect(saved.first?.id == message.id)
            await recorder.record(message.id)
        }
        #expect(try await store.messages(accountID: "alice", chatID: "bob").first?.transportState == .unconfirmed)
        try await sender.drain(accountID: "alice") { message in await recorder.record(message.id) }
        #expect(await recorder.ids == ["wire-1"])
        try await store.retryOutgoing(accountID: "alice", messageID: "wire-1")
        try await sender.drain(accountID: "alice") { message in await recorder.record(message.id) }
        #expect(await recorder.ids == ["wire-1", "wire-1"])
    }

    @Test func aMessageReturnedDuringARunWaitsForALaterOne() async throws {
        let (store, _) = try await fixture()
        try await store.saveEncryptionState(accountID: "alice", expectedRevision: nil, data: Data([0]))
        try await store.sealQueuedOutgoing(accountID: "alice", messageID: "wire-1", profile: "modern", expectedRevision: 1, state: Data([1]),
                                           wire: Data([1]), authenticateWireID: true)
        try await store.enqueueOutgoing(StoredMessage(id: "wire-2", accountID: "alice", chatID: "bob", senderID: "alice", body: "Again", isOutgoing: true))
        let recorder = Recorder()
        try await OutboxSender(store: store).drain(accountID: "alice", messageIDs: ["wire-1", "wire-2"]) { message in
            await recorder.record(message.id)
            guard message.id == "wire-2" else { return }
            let returned = try await store.rejectOutgoing(accountID: "alice", chatID: "bob", wireID: "wire-1", rejection: "resource-constraint",
                                                             temporary: true)
            #expect(returned?.isRetried == true)
        }
        #expect(await recorder.ids == ["wire-1", "wire-2"])
    }

    @Test func finalTrustRejectionWithoutTransportKeepsQueued() async throws {
        let (store, _) = try await fixture()
        let sender = OutboxSender(store: store)
        await #expect(throws: OutboxSendFailure.self) {
            try await sender.drain(accountID: "alice", messageIDs: ["wire-1"]) { _ in throw OutboxSendFailure.notAttempted }
        }
        #expect(try await store.messages(accountID: "alice", chatID: "bob").first?.transportState == .queued)
    }

    // The client checks a room before it journals or writes anything, so its refusal is never an uncertain send.
    @Test func aRefusedGroupSendIsPreparedAgainAndSentOnce() async throws {
        let (store, _) = try await fixture()
        let sender = OutboxSender(store: store), prepared = Recorder(), written = Recorder()
        try await OutboxDrain.preparingAgainAfterRefusal(while: { true }) {
            let state = try await store.messages(accountID: "alice", chatID: "bob").first?.transportState
            #expect(state == .queued)
            await prepared.record("pass")
            return ["wire-1"]
        } send: { ids in
            try await sender.drain(accountID: "alice", messageIDs: ids) { message in
                if await prepared.ids.count == 1 { throw XMPPGroupError.membershipChanged }
                await written.record(message.id)
            }
        }
        #expect(await prepared.ids.count == 2)
        #expect(await written.ids == ["wire-1"])
        await #expect(throws: OutboxSendFailure.notAttempted) {
            try await OutboxDrain.preparingAgainAfterRefusal(while: { false }) {
                await prepared.record("lost connection")
                return []
            } send: { _ in throw OutboxSendFailure.notAttempted }
        }
        #expect(await prepared.ids.count == 3)
        #expect(try await store.messages(accountID: "alice", chatID: "bob").first?.transportState == .unconfirmed)
    }

    @Test func aMessageRefusedByAClosedClientStaysQueued() async throws {
        let (store, _) = try await fixture()
        let client = XMPPClient()
        await #expect(throws: OutboxSendFailure.self) {
            try await OutboxSender(store: store).drain(accountID: "alice") { try await client.sendMessage(to: "bob@example.org", body: $0.body, id: $0.id) }
        }
        #expect(try await store.messages(accountID: "alice", chatID: "bob").first?.transportState == .queued)
    }

    @Test func socketFailureRemainsUnconfirmed() async throws {
        let (store, _) = try await fixture()
        let sender = OutboxSender(store: store)
        await #expect(throws: Simulated.self) {
            try await sender.drain(accountID: "alice") { _ in throw Simulated.lostSocket }
        }
        #expect(try await store.messages(accountID: "alice", chatID: "bob").first?.transportState == .unconfirmed)
    }

    @Test func cancellationBeforeTransportKeepsQueued() async throws {
        let (store, _) = try await fixture()
        let sender = OutboxSender(store: store)
        let recorder = Recorder()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await sender.drain(accountID: "alice") { message in await recorder.record(message.id) }
        }
        try await task.value
        #expect(await recorder.ids.isEmpty)
        #expect(try await store.messages(accountID: "alice", chatID: "bob").first?.transportState == .queued)
    }

    @Test func cancellationAfterClaimBeforeSocketReleasesClaim() async throws {
        let (store, _) = try await fixture()
        let sender = OutboxSender(store: store)
        let recorder = Recorder()
        let task = Task {
            try await sender.drain(accountID: "alice", send: { message in
                await recorder.record(message.id)
            }, didChange: {
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        try await task.value
        #expect(await recorder.ids.isEmpty)
        #expect(try await store.messages(accountID: "alice", chatID: "bob").first?.transportState == .queued)
    }
}

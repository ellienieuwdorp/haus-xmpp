import Foundation
import MessageStore
import OMEMO
import Testing
import XMPPProtocol
@testable import MessagingCore

private let alice = "alice@example.org", bob = "bob@example.org"

// Two accounts that find each other's published keys.
private struct PairedTransport: OMEMOTransport {
    let account: String
    let published: [String: NullTransport]

    func fetchOMEMODevices(for jid: String, profile: XMPPOMEMOProfile) async throws -> [UInt32] {
        try await published[jid]?.fetchOMEMODevices(for: jid, profile: profile) ?? []
    }
    func fetchOMEMOBundle(for jid: String, deviceID: UInt32, profile: XMPPOMEMOProfile) async throws -> XMPPOMEMOBundle {
        guard let owner = published[jid] else { throw XMPPIQError.stanza(condition: "item-not-found") }
        return try await owner.fetchOMEMOBundle(for: jid, deviceID: deviceID, profile: profile)
    }
    func publishOMEMODevices(_ devices: [UInt32], profile: XMPPOMEMOProfile) async throws {
        try await published[account]?.publishOMEMODevices(devices, profile: profile)
    }
    func publishOMEMOBundle(_ bundle: XMPPOMEMOBundle) async throws { try await published[account]?.publishOMEMOBundle(bundle) }
}

// The notification extension is the first to see a device: nobody opened the app since it was added.
struct FirstContactNotificationTests {
    @Test(arguments: [XMPPOMEMOProfile.legacy, .modern])
    func theFirstMessageOfANewDeviceShowsItsText(_ profile: XMPPOMEMOProfile) async throws {
        #expect(try await posted(profile: profile, knowsSender: true) == ["Hello from my new phone"])
    }

    @Test func aStrangersFirstMessageShowsNoText() async throws {
        #expect(try await posted(profile: .modern, knowsSender: false) == [NotificationPlanner.requestBody])
    }

    private func posted(profile: XMPPOMEMOProfile, knowsSender: Bool) async throws -> [String] {
        let directory = FileManager.default.temporaryDirectory.appending(path: "first-contact-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let published = [alice: NullTransport(account: alice), bob: NullTransport(account: bob)]
        func account(_ jid: String) async throws -> (MessageStore, OMEMOService, PairedTransport) {
            let store = try MessageStore(url: directory.appending(path: "\(jid).sqlite"))
            try await store.acquireTransportOwnership()
            let encryption = OMEMOService(store: store, protection: try StateProtection(key: Data(repeating: 7, count: 32)))
            let transport = PairedTransport(account: jid, published: published)
            try await encryption.initialize(account: jid, transport: transport)
            return (store, encryption, transport)
        }
        let (store, encryption, transport) = try await account(alice)
        let (sending, sender, sendersTransport) = try await account(bob)
        if knowsSender { try await store.upsertChat(accountID: alice, chatID: bob, title: "Bob") }

        try await sending.upsertChat(accountID: bob, chatID: alice, title: "Alice")
        try await sending.enqueueOutgoing(StoredMessage(id: "m1", accountID: bob, chatID: alice, senderID: bob, body: "Hello from my new phone",
                                                        isOutgoing: true, encryptionProfile: profile.rawValue))
        try await sender.prepareQueuedMessages(account: bob, transport: sendersTransport)
        let message = XMPPEncryptedMessage(id: "m1", from: bob + "/phone", to: alice, originID: "m1",
                                           envelope: try await sender.outgoingEnvelope(account: bob, messageID: "m1"), hasFallbackBody: true)
        _ = try? await encryption.receive(account: alice, message: message, transport: transport)
        #expect(try await encryption.hasDurableIncomingDisposition(account: alice, message: message))

        let posting = FakePosting(), progress = NotificationRunProgress()
        try await NotificationPresenter(posting: posting).present(store: store, accountID: alice, progress: progress)
        #expect(progress.isCommitted)
        try await store.close()
        try await sending.close()
        return await posting.added.map(\.body)
    }
}

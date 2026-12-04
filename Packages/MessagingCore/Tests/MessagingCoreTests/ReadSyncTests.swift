import Foundation
import Testing
import MessageStore
import XMPPProtocol
import OMEMO
@testable import MessagingCore

struct ReadSyncTests {
    private let account = "alice@localhost", peer = "bob@localhost"

    private func fixture() async throws -> (MessageStore, OMEMOService) {
        let store = try MessageStore(url: FileManager.default.temporaryDirectory.appending(path: "readsync-\(UUID()).sqlite"))
        try await store.acquireTransportOwnership()
        try await store.saveEncryptionState(accountID: account, expectedRevision: nil, data: Data([0]))
        for (index, id) in ["m1", "m2"].enumerated() {
            let message = StoredMessage(id: id, accountID: account, chatID: peer, senderID: peer, body: "Synthetic",
                                        sentAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)), encryptionProfile: "modern", wireID: id)
            try await store.commitEncryptedIncoming(accountID: account, sender: peer, digest: id, expectedRevision: index + 1, state: Data([UInt8(index + 1)]),
                                                    message: message, archiveStanzaID: "s-" + id)
        }
        return (store, OMEMOService(store: store, protection: try StateProtection(key: Data(repeating: 7, count: 32))))
    }

    @Test func pullAppliesOwnItemsAndIgnoresUnknownOrRefused() async throws {
        let (store, encryption) = try await fixture()
        let sync = ReadSync(store: store)
        // A server without the node, or one that refuses: nothing changes, nothing fails.
        #expect(try await !sync.pull(account: account, encryption: encryption, fetch: { throw XMPPIQError.stanza(condition: "feature-not-implemented") }))
        // Nor does a slow or lost connection: the pull is best effort wherever it runs.
        #expect(try await !sync.pull(account: account, encryption: encryption, fetch: { throw XMPPClientError.timedOut }))
        #expect(try await !sync.pull(account: account, encryption: encryption, fetch: { throw XMPPClientError.notConnected }))
        #expect(try await !sync.pull(account: account, encryption: encryption, fetch: { throw XMPPClientError.connectionClosed }))
        await #expect(throws: CancellationError.self) { try await sync.pull(account: account, encryption: encryption, fetch: { throw CancellationError() }) }
        #expect(try await !sync.pull(account: account, encryption: encryption, fetch: { [XMPPDisplayedItem(chat: "bob@localhost", stanzaID: "unknown", by: "alice@localhost")] }))
        #expect(try await store.pendingNotifications(accountID: account).claimed.count == 2)
        try await store.commitEncryptedIncoming(accountID: account, sender: peer, digest: "m3", expectedRevision: 3, state: Data([3]),
            message: StoredMessage(id: "m3", accountID: account, chatID: peer, senderID: peer, body: "Synthetic", sentAt: Date(timeIntervalSince1970: 1_800_000_010),
                                   encryptionProfile: "modern", wireID: "m3"), archiveStanzaID: "s-m3")
        #expect(try await sync.pull(account: account, encryption: encryption, fetch: { [XMPPDisplayedItem(chat: "bob@localhost", stanzaID: "s-m3", by: "alice@localhost")] }))
        #expect(try await store.readPointer(accountID: account, chatID: peer)?.messageID == "m3")
        // Read on another device before this run's claim: nothing is left to alert.
        #expect(try await store.pendingNotifications(accountID: account).claimed.count == 0)
    }

    @Test func pushPublishesLocalReadsOnceAndKeepsFailuresPending() async throws {
        let (store, _) = try await fixture()
        let sync = ReadSync(store: store)
        #expect(try await store.markRead(accountID: account, chatID: peer, throughMessageID: "m1"))
        struct Refused: Error {}
        await #expect(throws: Refused.self) { try await sync.push(account: account, publish: { _ in throw Refused() }) }
        #expect(try await store.readPointer(accountID: account, chatID: peer)?.publishPending == true)
        let published = Published()
        #expect(try await sync.push(account: account, publish: { await published.add($0) }) == 1)
        #expect(await published.items == [XMPPDisplayedItem(chat: peer, stanzaID: "s-m1", by: account)])
        #expect(try await sync.push(account: account, publish: { await published.add($0) }) == 0)
        #expect(try await store.markRead(accountID: account, chatID: peer, throughMessageID: "m2"))
        #expect(try await sync.push(account: account, publish: { await published.add($0) }) == 1)
        #expect(await published.items.map(\.stanzaID) == ["s-m1", "s-m2"])
    }

    @Test func processorAppliesDisplayedSyncEvents() async throws {
        let (store, encryption) = try await fixture()
        let processor = InboundProcessor(encryption: encryption, client: XMPPClient(labCertificateAuthority: nil), account: account)
        #expect(try await processor.process(.displayedSync([XMPPDisplayedItem(chat: peer, stanzaID: "s-m2", by: account)])) == .stored)
        #expect(try await store.readPointer(accountID: account, chatID: peer)?.messageID == "m2")
        #expect(try await store.unreadCounts(accountID: account).isEmpty)
    }

    // One of the account's devices. `node` stands for the server's item, which each publish replaces and sends to every device.
    private struct Device {
        let store: MessageStore
        let encryption: OMEMOService
        let processor: InboundProcessor

        init(account: String, peer: String, messages: [String]) async throws {
            store = try MessageStore(url: FileManager.default.temporaryDirectory.appending(path: "readsync-\(UUID()).sqlite"))
            try await store.acquireTransportOwnership()
            try await store.saveEncryptionState(accountID: account, expectedRevision: nil, data: Data([0]))
            encryption = OMEMOService(store: store, protection: try StateProtection(key: Data(repeating: 7, count: 32)))
            processor = InboundProcessor(encryption: encryption, client: XMPPClient(labCertificateAuthority: nil), account: account)
            for (index, id) in messages.enumerated() { try await receive(id, at: index, account: account, peer: peer) }
        }

        func receive(_ id: String, at second: Int, account: String, peer: String) async throws {
            let revision = try #require(try await store.encryptionStateRevision(accountID: account))
            let message = StoredMessage(id: id, accountID: account, chatID: peer, senderID: peer, body: "Synthetic",
                                        sentAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(second)), encryptionProfile: "modern", wireID: id)
            try await store.commitEncryptedIncoming(accountID: account, sender: peer, digest: id, expectedRevision: revision, state: Data([1]),
                                                    message: message, archiveStanzaID: "s-" + id)
        }

        func connect(account: String, node: Published) async throws {
            let item = await node.items.last
            _ = try await ReadSync(store: store).pull(account: account, encryption: encryption, fetch: { item.map { [$0] } ?? [] })
        }
    }

    // Publishes and delivers until nobody has anything left to publish; the number of publications, or nil when it never ends.
    private func settle(_ devices: [Device], node: Published) async throws -> Int? {
        var total = 0
        for _ in 0..<10 {
            var published = 0
            for device in devices {
                let before = await node.items.count
                published += try await ReadSync(store: device.store).push(account: account, publish: { await node.add($0) })
                for item in await node.items.dropFirst(before) {
                    for receiver in devices { _ = try await receiver.processor.process(.displayedSync([item])) }
                }
            }
            if published == 0 { return total }
            total += published
        }
        return nil
    }

    @Test func devicesThatOrderMessagesDifferentlySettleAndStillShareReads() async throws {
        let node = Published()
        let phone = try await Device(account: account, peer: peer, messages: ["m1", "m2"])
        let mac = try await Device(account: account, peer: peer, messages: ["m2", "m1"])
        let devices = [phone, mac]
        for device in devices { try await device.store.markChatRead(accountID: account, chatID: peer) }
        #expect(try await settle(devices, node: node) == 2)

        // Each connection may repair the node once.
        for device in devices { try await device.connect(account: account, node: node) }
        #expect(try #require(try await settle(devices, node: node)) <= 1)

        // Both were offline while one of them read on: the other learns it, whichever connects first.
        for (read, other, id) in [(phone, mac, "m3"), (mac, phone, "m4")] {
            for device in devices { try await device.receive(id, at: id == "m3" ? 10 : 20, account: account, peer: peer) }
            try await read.store.markChatRead(accountID: account, chatID: peer)
            try await other.connect(account: account, node: node)
            try await read.connect(account: account, node: node)
            #expect(try await settle([read], node: node) == 1)
            try await other.connect(account: account, node: node)
            #expect(try await other.store.unreadCounts(accountID: account).isEmpty)
            #expect(try await settle(devices, node: node) == 0)
        }
    }
}

private actor Published {
    var items: [XMPPDisplayedItem] = []
    func add(_ item: XMPPDisplayedItem) { items.append(item) }
}

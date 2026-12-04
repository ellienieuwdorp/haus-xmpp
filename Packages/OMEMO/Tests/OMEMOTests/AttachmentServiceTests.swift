import Foundation
import MessageStore
import XCTest
import XMPPProtocol
@testable import OMEMO

// A file is sealed once, replayable as its exact envelope, and decoded into a stored attachment without network.
@MainActor
final class AttachmentServiceTests: XCTestCase {
    func testALegacyLinkSharesItsCachedFileOnlyWithTheSameKey() throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        func cacheKey(_ key: UInt8) throws -> String {
            let link = "aesgcm://uploads.localhost/a/photo.jpg#" + Data(repeating: key, count: 44).hexString
            return try f.a.storedAttachment(try XCTUnwrap(MessageContent.FileSharing.fromAESGCMBody(link)), account: f.alice).hash
        }
        XCTAssertEqual(try cacheKey(1), try cacheKey(1))
        XCTAssertNotEqual(try cacheKey(1), try cacheKey(2))
        XCTAssertNil(Data(hex: try cacheKey(1)), "never taken for the hash of the file")
    }

    func testUploadedFileMessageSealsReplaysAndArrivesAsAttachment() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let plain = Data("photo bytes".utf8)
        let sealed = try AttachmentTransfer.seal(plain)
        var attachment = StoredAttachment(name: "beach.jpg", mediaType: "image/jpeg", size: plain.count, width: 4, height: 3,
                                          hash: Data.sha256(plain).hexString, cipherHash: Data.sha256(sealed.ciphertext).hexString,
                                          secret: try f.a.sealAttachmentSecret(account: f.alice, key: sealed.key, iv: sealed.iv), uploadState: .pending)
        try await f.aStore.upsertChat(accountID: f.alice, chatID: f.bob, title: "Bob")
        let message = StoredMessage(id: "file-1", accountID: f.alice, chatID: f.bob, senderID: f.alice, body: "", isOutgoing: true, attachment: attachment)
        _ = try await f.aStore.enqueueOutgoing(message)
        // Not uploaded yet: preparation leaves it alone.
        let blocked = try await f.a.prepareAvailableMessages(account: f.alice, transport: f.aTransport).messageIDs
        XCTAssertTrue(blocked.isEmpty)
        try await f.aStore.setAttachmentUploadTask(accountID: f.alice, messageID: message.id, taskID: 1, url: "https://uploads.localhost:5281/get/beach.jpg")
        try await f.aStore.markAttachmentUploaded(accountID: f.alice, messageID: message.id)
        attachment.url = "https://uploads.localhost:5281/get/beach.jpg"; attachment.uploadState = .uploaded
        let ready = try await f.a.prepareAvailableMessages(account: f.alice, transport: f.aTransport).messageIDs
        XCTAssertEqual(ready, [message.id])
        let envelope = try await f.a.outgoingEnvelope(account: f.alice, messageID: message.id)
        let xml = try XMPPClient.encryptedMessageXML(to: f.bob, envelope: envelope, id: message.id)
        let replayable = try await f.a.canReplay(account: f.alice, xml: xml)
        XCTAssertTrue(replayable, "An unacked file message in the journal still permits resumption")
        // Bob decodes the metadata and the sealed key; the bytes stay on the upload server.
        let incoming = XMPPEncryptedMessage(id: message.id, from: f.alice + "/phone", to: f.bob, originID: message.id, envelope: envelope)
        do { _ = try await f.b.receive(account: f.bob, message: incoming, transport: f.bTransport) } catch {}
        for device in try await f.b.overview(account: f.bob, peer: f.alice).devices where device.active { try await f.b.setTrust(account: f.bob, deviceID: device.id, trust: .accepted) }
        try await f.b.retryPendingIncoming(account: f.bob, transport: f.bTransport)
        let messages = try await f.bStore.messages(accountID: f.bob, chatID: f.alice)
        let stored = try XCTUnwrap(messages.first)
        XCTAssertEqual(stored.body, "")
        let received = try XCTUnwrap(stored.attachment)
        XCTAssertEqual(received.name, "beach.jpg")
        XCTAssertEqual(received.url, attachment.url)
        XCTAssertEqual(received.hash, attachment.hash)
        XCTAssertEqual(received.cipherHash, attachment.cipherHash)
        XCTAssertNil(received.uploadState)
        let secret = try XCTUnwrap(try f.b.openAttachmentSecret(account: f.bob, secret: received.secret))
        XCTAssertEqual(try AttachmentTransfer.open(sealed.ciphertext, key: secret.key, iv: secret.iv,
                                                   expectedCipherHash: Data(hex: received.cipherHash!), expectedPlainHash: Data(hex: received.hash)), plain)
    }

    // A file reply keeps its reply when sealed for modern; after a legacy fallback the seal drops the reference and
    // the stored quote.
    func testSealedFileKeepsItsReplyOnlyWhereTheEnvelopeCarriesIt() async throws {
        for profile in [XMPPOMEMOProfile.modern, .legacy] {
            let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
            try await f.initialize(profile)
            let plain = Data("photo bytes".utf8)
            let sealed = try AttachmentTransfer.seal(plain)
            let attachment = StoredAttachment(name: "beach.jpg", mediaType: "image/jpeg", size: plain.count, width: 4, height: 3,
                                              hash: Data.sha256(plain).hexString, cipherHash: Data.sha256(sealed.ciphertext).hexString,
                                              secret: try f.a.sealAttachmentSecret(account: f.alice, key: sealed.key, iv: sealed.iv), uploadState: .pending)
            try await f.aStore.upsertChat(accountID: f.alice, chatID: f.bob, title: "Bob")
            let reply = MessageReply(messageID: "earlier", senderID: f.alice, body: "Ten it is", wireID: "earlier")
            _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: "file-1", accountID: f.alice, chatID: f.bob, senderID: f.alice, body: "",
                                                                 isOutgoing: true, reply: reply, attachment: attachment))
            try await f.aStore.setAttachmentUploadTask(accountID: f.alice, messageID: "file-1", taskID: 1, url: "https://uploads.localhost:5281/get/beach.jpg")
            try await f.aStore.markAttachmentUploaded(accountID: f.alice, messageID: "file-1")
            let preparation = try await f.a.prepareAvailableMessages(account: f.alice, transport: f.aTransport)
            XCTAssertEqual(preparation.messageIDs, ["file-1"], "\(profile)")
            // The caller is told, so it can say the file went without its reply.
            XCTAssertEqual(preparation.droppedReplies, profile == .modern ? [] : ["file-1"], "\(profile)")
            let stored = try await f.aStore.messages(accountID: f.alice, chatID: f.bob).first { $0.id == "file-1" }
            XCTAssertEqual(stored?.reply, profile == .modern ? reply : nil, "\(profile)")
        }
    }

    func testGroupFilesArriveWithTheirKeyAndUnencryptedOnesNeverSeal() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = RoomFixture(), roomID = "private@conference.localhost", url = "https://uploads.localhost:5281/get/beach.jpg"
        let at = GroupTransport(base: f.aTransport, room: room), bt = GroupTransport(base: f.bTransport, room: room)
        let plain = Data("photo bytes".utf8), sealed = try AttachmentTransfer.seal(plain)
        try await f.aStore.upsertChat(accountID: f.alice, chatID: roomID, title: "Private group")
        for (id, key, iv) in [("plain", nil, nil), ("photo", sealed.key, sealed.iv)] {
            let attachment = StoredAttachment(name: "beach.jpg", mediaType: "image/jpeg", size: plain.count, hash: Data.sha256(plain).hexString,
                                              cipherHash: key == nil ? nil : Data.sha256(sealed.ciphertext).hexString,
                                              secret: try f.a.sealAttachmentSecret(account: f.alice, key: key, iv: iv), url: url, uploadState: .uploaded)
            _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: id, accountID: f.alice, chatID: roomID, senderID: f.alice, body: "",
                                                                 isOutgoing: true, attachment: attachment))
        }
        do { try await f.a.prepareGroupMessage(account: f.alice, messageID: "plain", room: roomID, transport: at); XCTFail("No key, no message") }
        catch { XCTAssertEqual(error as? OMEMOError, .invalidContent) }
        try await f.a.prepareGroupMessage(account: f.alice, messageID: "photo", room: roomID, transport: at)
        let prepared = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: "photo", room: roomID, transport: at)
        let incoming = try XMPPEncryptedGroupMessage(id: "photo", room: roomID, occupant: roomID + "/nickname", sender: f.alice, envelope: prepared.envelope)
        let inserted = try await f.b.receiveGroup(account: f.bob, message: incoming, transport: bt)
        XCTAssertTrue(inserted)
        let stored = try await f.bStore.messages(accountID: f.bob, chatID: roomID)
        XCTAssertEqual(stored.map(\.body), [""])
        let received = try XCTUnwrap(stored.first?.attachment)
        XCTAssertEqual(received.url, url)
        let secret = try XCTUnwrap(try f.b.openAttachmentSecret(account: f.bob, secret: received.secret))
        XCTAssertEqual([secret.key, secret.iv], [sealed.key, sealed.iv])
        let alerts = try await f.bStore.pendingNotifications(accountID: f.bob).candidates
        XCTAssertEqual(alerts.filter(\.isGroup).map(\.chatID), [roomID])
    }
}

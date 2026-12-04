import Foundation
import XCTest
import MessageStore
import XMPPProtocol
@testable import OMEMO

@MainActor final class GroupReplayTests: XCTestCase {
    func testOnlyOurExactGroupMessageToTrustedDevicesMayBeWithheldFromAResume() async throws {
        let f = try ServiceFixture(); addTeardownBlock { try await f.cleanup() }
        try await f.initialize(.modern)
        let room = "private@conference.localhost"
        let transport = GroupTransport(base: f.aTransport, room: RoomFixture())
        try await f.aStore.upsertChat(accountID: f.alice, chatID: room, title: "Private group")
        _ = try await f.aStore.enqueueOutgoing(StoredMessage(id: "g", accountID: f.alice, chatID: room, senderID: f.alice, body: "Hi", isOutgoing: true))
        try await f.a.prepareGroupMessage(account: f.alice, messageID: "g", room: room, transport: transport)
        let envelope = try await f.a.outgoingGroupEnvelope(account: f.alice, messageID: "g", room: room, transport: transport).envelope
        let xml = try XMPPClient.encryptedGroupMessageXML(room: room, envelope: envelope, id: "g")

        let own = try await f.a.sealedForGroup(account: f.alice, id: "g", xml: xml)
        XCTAssertTrue(own)
        let withPlaintext = xml.replacingOccurrences(of: "</message>", with: "<body>Hi</body></message>")
        for (id, altered) in [("g", withPlaintext), ("unknown", xml.replacingOccurrences(of: "id='g'", with: "id='unknown'"))] {
            let accepted = try await f.a.sealedForGroup(account: f.alice, id: id, xml: altered)
            XCTAssertFalse(accepted, id)
        }

        let devices = try await f.a.refreshGroupDevices(account: f.alice, room: room, transport: transport).devices
        let recipient = try XCTUnwrap(devices.first { $0.jid == f.bob && $0.active })
        try await f.a.setTrust(account: f.alice, deviceID: recipient.id, trust: .rejected)
        let revoked = try await f.a.sealedForGroup(account: f.alice, id: "g", xml: xml)
        XCTAssertFalse(revoked)
    }
}

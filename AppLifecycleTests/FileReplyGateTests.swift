import XCTest
import MessageStore
import XMPPProtocol
@testable import HausXMPP

// Files alone carry a reply only as a bare XEP-0461 reference in a modern envelope, to our own direct message.
final class FileReplyGateTests: XCTestCase {
    private let account = "me@example.test"
    private let chat = "alex@example.test"

    private func message(outgoing: Bool = true, sent: Bool = true, chatID: String? = nil, wireID: String? = nil) -> StoredMessage {
        StoredMessage(id: "m1", accountID: account, chatID: chatID ?? chat, senderID: outgoing ? account : chat, body: "Ten it is",
                      isOutgoing: outgoing, transportState: outgoing && sent ? .serverAccepted : nil, wireID: wireID)
    }

    private func gate(_ source: StoredMessage, chatID: String? = nil, isGroup: Bool = false, isDemo: Bool = false,
                      profile: XMPPOMEMOProfile?) -> Bool {
        AppModel.filesAloneCanReply(to: source, accountID: account, chatID: chatID ?? chat, isGroup: isGroup, isDemo: isDemo, chatProfile: profile)
    }

    func testOnlyAnOwnSentMessageInAModernChatCarriesTheReply() {
        XCTAssertTrue(gate(message(), profile: .modern))
        // Legacy OMEMO has no envelope: the reference would travel in clear.
        XCTAssertFalse(gate(message(), profile: .legacy))
        XCTAssertFalse(gate(message(), profile: nil))
        XCTAssertFalse(gate(message(outgoing: false), profile: .modern))
        // An own message with no transport state was never sent, so the peer does not hold its ID.
        XCTAssertFalse(gate(message(sent: false), profile: .modern))
        XCTAssertFalse(gate(message(), isGroup: true, profile: .modern))
        XCTAssertFalse(gate(message(chatID: "sam@example.test"), profile: .modern))
    }

    func testSampleChatsFollowTheOwnMessageRuleWithoutEncryption() {
        XCTAssertTrue(gate(message(sent: false), isDemo: true, profile: nil))
        XCTAssertFalse(gate(message(outgoing: false), isDemo: true, profile: nil))
    }

    func testADirectMessageIsReferencedByTheIDItsSenderGaveIt() {
        XCTAssertEqual(ComposerPlan.replyWireID(of: message(), isGroup: false), "m1")
        XCTAssertNil(ComposerPlan.replyWireID(of: message(), isGroup: true))
        XCTAssertEqual(ComposerPlan.replyWireID(of: message(outgoing: false, wireID: "peer-origin"), isGroup: false), "peer-origin")
        XCTAssertNil(ComposerPlan.replyWireID(of: message(outgoing: false, wireID: "peer-origin"), isGroup: true))
        XCTAssertEqual(ComposerPlan.replyWireID(of: message(sent: false, wireID: "other-device-origin"), isGroup: false), "other-device-origin",
                       "our own send from another device")
        XCTAssertNil(ComposerPlan.replyWireID(of: message(outgoing: false), isGroup: false))
        XCTAssertNil(ComposerPlan.replyWireID(of: message(sent: false), isGroup: false))
        XCTAssertNil(ComposerPlan.replyWireID(of: message(outgoing: false, wireID: "peer origin"), isGroup: false), "not an identifier we can send")
    }
}

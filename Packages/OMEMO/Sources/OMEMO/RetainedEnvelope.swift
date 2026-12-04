import Foundation
import MessageStore
import XMPPProtocol

// Without the IDs, no reaction, reply, edit or read mark on the message reaches its author.
struct RetainedEnvelope: Codable {
    let from: String, to: String?
    let envelope: XMPPOMEMOEnvelope
    let provenance: XMPPMessageProvenance
    var sentAt: Date?
    let replaces: String?
    // From here on, nil in older rows.
    let expectsBubble: Bool?
    var timeSource: MessageTimeSource?
    private(set) var stanzaID: String?
    private(set) var originID: String?
    private(set) var archiveStanzaID: String?
    private(set) var requestsReceipt: Bool?

    init(_ message: XMPPEncryptedMessage, sentAt: Date?, expectsBubble: Bool) {
        from = message.from; to = message.to; envelope = message.envelope; provenance = message.provenance
        self.sentAt = sentAt ?? Date(); timeSource = message.timeSource(sentAt)
        replaces = message.replaces; self.expectsBubble = expectsBubble
        fillIdentifiers(from: message)
    }

    mutating func fillIdentifiers(from message: XMPPEncryptedMessage) {
        stanzaID = stanzaID ?? Self.storable(message.id)
        originID = originID ?? Self.storable(message.originID)
        archiveStanzaID = archiveStanzaID ?? Self.storable(message.archiveStanzaID)
        requestsReceipt = requestsReceipt ?? message.requestsReceipt
    }

    // The store refuses longer IDs.
    private static func storable(_ id: String?) -> String? { id.flatMap { (1...1_024).contains($0.utf8.count) ? $0 : nil } }

    // Without the hint it counts as a bubble, so a rejected device's message leaves a placeholder.
    func message(digest: String) -> XMPPEncryptedMessage {
        var message = XMPPEncryptedMessage(id: stanzaID ?? digest, from: from, to: to, originID: originID, envelope: envelope, provenance: provenance,
                                           requestsReceipt: requestsReceipt ?? false, hasFallbackBody: expectsBubble ?? true, replaces: replaces)
        message.archiveStanzaID = archiveStanzaID
        return message
    }
}

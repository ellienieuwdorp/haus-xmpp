import Foundation
import Testing
@testable import XMPPProtocol

// Four malformed inner shapes in archive results: outer provenance still throws, inner content becomes a rejected
// entry. Inner messages carry xmlns='jabber:client' as servers send them: inside <forwarded/> an unqualified
// <message/> would inherit urn:xmpp:forward:0.

private let account = "alice@localhost"
private func probeQuery(limit: Int = 10) -> ArchiveQuery {
    ArchiveQuery(queryID: "q", accountBareJID: account, accountFullJID: account + "/ios", limit: limit)
}
private func probe(_ id: String, _ inner: String, wrapperFrom: String? = nil, wrapperTo: String = "alice@localhost/ios", queryID: String = "q",
                   forwardedExtra: String = "", resultExtra: String = "",
                   delay: String = "<delay xmlns='urn:xmpp:delay' stamp='2026-09-01T10:00:00Z'/>") -> String {
    let from = wrapperFrom.map { " from='\($0)'" } ?? ""
    return "<message xmlns='jabber:client'\(from) to='\(wrapperTo)'><result xmlns='urn:xmpp:mam:2' queryid='\(queryID)' id='\(id)'><forwarded xmlns='urn:xmpp:forward:0'>\(delay)\(forwardedExtra)\(inner)</forwarded>\(resultExtra)</result></message>"
}
private let serverNotice = "<message xmlns='jabber:client' from='localhost' to='alice@localhost' type='normal' id='n1'>"
    + "<body>Maintenance tonight</body></message>"
private let emeOnly = "<message xmlns='jabber:client' from='bob@localhost/x' to='alice@localhost' type='chat' id='m2'>"
    + "<encryption xmlns='urn:xmpp:eme:0' namespace='urn:xmpp:openpgp:0'/><body>locked</body></message>"
private let unknownOMEMO = "<message xmlns='jabber:client' from='bob@localhost/x' to='alice@localhost' type='chat' id='m3'>"
    + "<encrypted xmlns='urn:xmpp:omemo:1'><header sid='1'/></encrypted></message>"
private let malformedKey = "<message xmlns='jabber:client' from='bob@localhost/x' to='alice@localhost' type='chat' id='m4'><encrypted xmlns='eu.siacs.conversations.axolotl'><header sid='7'><key rid='9'>@@notbase64@@</key><iv>AAAAAAAAAAAAAAAA</iv></header><payload>AAAA</payload></encrypted></message>"
private let plain = "<message xmlns='jabber:client' from='bob@localhost/x' to='alice@localhost' type='chat' id='p'><body>hello</body></message>"

@Test func archiveDirectBranchIsTotalForTheFourProbeShapes() throws {
    var query = probeQuery()
    for (index, inner) in [serverNotice, emeOnly, unknownOMEMO, malformedKey].enumerated() {
        try query.receive(recoveryNode(probe("\(index + 1)", inner)))
    }
    #expect(query.messages.count == 4)
    #expect(query.messages.map(\.rejectedContent) == [.foreignSender, .unsupportedDirectContent, .unsupportedDirectContent, .malformedEncryptedContent])
    #expect(query.messages.map(\.rejectedPeer) == [nil, "bob@localhost", "bob@localhost", "bob@localhost"])
    #expect(query.messages.allSatisfy { !$0.rejectedOutgoing && $0.rejectionArchive == account })
    // Nothing from a rejected entry reaches the application: no plaintext, no envelope, no event.
    #expect(query.messages.allSatisfy { $0.message == nil && $0.encryptedMessage == nil && $0.reaction == nil && $0.receipt == nil && $0.retraction == nil })
    #expect(query.messages.map(\.archiveID) == ["1", "2", "3", "4"])
    let fin = try recoveryNode("<iq type='result'><fin xmlns='urn:xmpp:mam:2' complete='true'>"
        + "<set xmlns='http://jabber.org/protocol/rsm'><first>1</first><last>4</last></set></fin></iq>")
    #expect(try query.finish(fin).lastID == "4")
}

// Prosody keeps a stanza returned to one of our resources in the own archive (mod_mam `should_store`, "bounce"). It
// echoes our ciphertext and must not become an unreadable message from the peer.
@Test func archivedBounceIsABounceAndNeverContent() throws {
    var query = probeQuery()
    let bounce = "<message xmlns='jabber:client' from='bob@localhost' to='alice@localhost/ios' type='error' id='sent-1'>"
        + "<encrypted xmlns='eu.siacs.conversations.axolotl'><header sid='7'><key rid='9'>AAAA</key><iv>AAAAAAAAAAAAAAAA</iv></header><payload>AAAA</payload></encrypted>"
        + "<error type='cancel'><service-unavailable xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error></message>"
    try query.receive(recoveryNode(probe("b1", bounce)))
    let entry = try #require(query.messages.first)
    #expect(entry.messageError == XMPPMessageError(id: "sent-1", from: "bob@localhost", condition: "service-unavailable", type: "cancel"))
    #expect(entry.rejectedContent == nil && entry.encryptedMessage == nil && entry.message == nil)
}

@Test func archiveRejectsOwnSendWithUnsupportedContentAsOutgoing() throws {
    var query = probeQuery()
    let ownEME = "<message xmlns='jabber:client' from='alice@localhost/phone' to='bob@localhost' type='chat' id='o1'>"
        + "<encryption xmlns='urn:xmpp:eme:0' namespace='urn:xmpp:openpgp:0'/><body>locked</body></message>"
    try query.receive(recoveryNode(probe("own", ownEME)))
    let entry = try #require(query.messages.first)
    #expect(entry.rejectedContent == .unsupportedDirectContent && entry.rejectedOutgoing && entry.rejectedPeer == "bob@localhost")
    // A second known-namespace envelope is ambiguous content, not a wrapper failure.
    let doubled = "<message xmlns='jabber:client' from='alice@localhost/phone' to='bob@localhost' type='chat' id='o2'>"
        + "<encrypted xmlns='urn:xmpp:omemo:2'><header sid='1'/></encrypted><encrypted xmlns='eu.siacs.conversations.axolotl'>"
        + "<header sid='1'/></encrypted></message>"
    try query.receive(recoveryNode(probe("own-2", doubled)))
    #expect(query.messages.last?.rejectedContent == .unsupportedDirectContent && query.messages.last?.rejectedOutgoing == true)
}

@Test func archiveWrapperProvenanceStillThrows() throws {
    var query = probeQuery(limit: 2)
    let shapes = [
        probe("a", plain, wrapperFrom: "evil@localhost"),
        probe("a", plain, wrapperTo: "alice@localhost/other"),
        probe("a", plain, queryID: "other"),
        probe("a b", plain),
        probe("a", plain, forwardedExtra: plain),                                          // two <message/> children
        probe("a", plain, forwardedExtra: "<delay xmlns='urn:xmpp:delay' stamp='2026-09-01T10:00:00Z'/>"), // two <delay/>
        probe("a", plain, resultExtra: "<extra xmlns='urn:example'/>"),                    // <result/> with two children
        probe("a", plain, delay: ""),                                                      // missing <delay/>
        probe("a", plain, delay: "<delay xmlns='urn:xmpp:delay' stamp='yesterday'/>")
    ]
    for xml in shapes {
        #expect(throws: XMPPIQError.malformedResponse) { try query.receive(recoveryNode(xml)) }
    }
    #expect(query.messages.isEmpty && query.identifiers.isEmpty)
    try query.receive(recoveryNode(probe("dup", plain)))
    #expect(throws: XMPPIQError.malformedResponse) { try query.receive(recoveryNode(probe("dup", plain))) }
    try query.receive(recoveryNode(probe("second", plain)))
    // The page is full: a third result is over the requested limit.
    #expect(throws: XMPPIQError.malformedResponse) { try query.receive(recoveryNode(probe("third", plain))) }
    #expect(query.messages.map(\.archiveID) == ["dup", "second"])
}

@Test func archiveToleratesUnknownForwardedChildren() throws {
    var query = probeQuery()
    let stanzaID = "<stanza-id xmlns='urn:xmpp:sid:0' id='x' by='alice@localhost'/>"
    try query.receive(recoveryNode(probe("1", plain, forwardedExtra: stanzaID)))
    let entry = try #require(query.messages.first)
    #expect(entry.message?.body == "hello" && entry.rejectedContent == nil)
    #expect(entry.timestamp == Date(timeIntervalSince1970: 1_788_256_800))
    // A redacted position may also carry unknown children beside its <delay/>.
    try query.receive(recoveryNode(probe("2", "", forwardedExtra: stanzaID)))
    #expect(query.messages.last?.archiveID == "2" && query.messages.last?.message == nil && query.messages.last?.rejectedContent == nil)
}

// A room member's plain message that nests a forward wrapper is inner content: recorded, never a failed page.
@Test func roomArchiveRecordsANestedWrapperInsteadOfThrowing() throws {
    let room = "team@rooms.localhost"
    var query = probeQuery()
    query.room = room
    let nested = "<message xmlns='jabber:client' type='groupchat' from='\(room)/bob'><body>x</body><forwarded xmlns='urn:xmpp:forward:0'/></message>"
    try query.receive(recoveryNode(probe("r1", nested, wrapperFrom: room)))
    let entry = try #require(query.messages.first)
    #expect(entry.archiveID == "r1" && query.identifiers == ["r1"])
    #expect(entry.rejectedContent == .unsupportedDirectContent && entry.rejectionArchive == room && entry.rejectedPeer == nil)
    #expect(entry.message == nil && entry.encryptedGroupMessage == nil)
}

private func rejectedNode(_ xml: String) throws -> XMPPProtocol.XMLNode {
    var parser = XMLStreamFramer()
    let frames = try parser.feed(Data(("<stream:stream xmlns='jabber:client' xmlns:stream='http://etherx.jabber.org/streams'>" + xml).utf8))
    guard case .rejected(let node) = frames.last else { throw XMPPIQError.malformedResponse }
    return node
}

// Past the depth limit only the server's wrapper is read: the entry is a rejection, its provenance still checked.
@Test func oversizedArchiveResultIsARejectionUnderItsWrapper() throws {
    // The wrapper takes three levels and the inner message a fourth, so 62 more pass live but not here.
    let deep = String(repeating: "<x xmlns='urn:example'>", count: 62) + String(repeating: "</x>", count: 62)
    let inner = "<message xmlns='jabber:client' from='bob@localhost/x' to='alice@localhost' type='chat' id='d'><body>hi</body>\(deep)</message>"
    var query = probeQuery()
    try query.receiveOversized(rejectedNode(probe("o1", inner)))
    let entry = try #require(query.messages.first)
    #expect(entry.archiveID == "o1" && entry.rejectedContent == .oversizedContent && entry.rejectionArchive == account)
    #expect(entry.rejectedPeer == nil && entry.message == nil && entry.encryptedMessage == nil)
    #expect(entry.timestamp == Date(timeIntervalSince1970: 1_788_256_800))
    #expect(throws: XMPPIQError.malformedResponse) { try query.receiveOversized(rejectedNode(probe("o2", inner, queryID: "other"))) }
    #expect(throws: XMPPIQError.malformedResponse) { try query.receiveOversized(rejectedNode(probe("o1", inner))) }
    #expect(query.messages.count == 1)
}

import Foundation
import Testing
@testable import XMPPProtocol

private func parsed(_ xml: String) throws -> XMPPProtocol.XMLNode { try XMLNode.parse(standalone: Data(xml.utf8)) }

private func event(from: String = "maya@example.test", node: String = "http://jabber.org/protocol/nick", _ change: String) throws -> XMPPProtocol.XMLNode {
    try parsed("<message xmlns='jabber:client' from='\(from)'><event xmlns='http://jabber.org/protocol/pubsub#event'>"
        + "<items node='\(node)'>\(change)</items></event></message>")
}

private func item(_ name: String) -> String { "<item id='current'><nick xmlns='http://jabber.org/protocol/nick'>\(name)</nick></item>" }

@Test func aContactsPublishedNameIsReadFromTheirOwnAccountOnly() throws {
    let named = try #require(ProfileWire.nameUpdate(event(item("Maya &lt;3\nBerg"))))
    #expect(named.owner == "maya@example.test" && named.name == "Maya <3 Berg")
    for removal in [item(""), "<retract id='current'/>"] {
        let removed = try #require(ProfileWire.nameUpdate(event(removal)), "\(removal)")
        #expect(removed.name == nil)
    }
    #expect(try ProfileWire.nameUpdate(event(from: "maya@example.test/phone", item("Maya"))) == nil, "a client can write any event itself")
    #expect(try ProfileWire.nameUpdate(event(node: "urn:xmpp:avatar:metadata", item("Maya"))) == nil)
    #expect(try ProfileWire.nameUpdate(parsed("<message xmlns='jabber:client' from='maya@example.test'>"
        + "<nick xmlns='http://jabber.org/protocol/nick'>M</nick></message>")) == nil)
}

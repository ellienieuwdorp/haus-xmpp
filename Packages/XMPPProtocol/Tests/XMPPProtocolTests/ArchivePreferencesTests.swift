import Foundation
import Testing
@testable import XMPPProtocol

private func result(_ prefs: String) throws -> XMPPProtocol.XMLNode {
    var parser = XMLStreamFramer()
    let iq = "<iq type='result' id='p1'>\(prefs)</iq>"
    let frames = try parser.feed(Data(("<stream:stream xmlns:stream='http://etherx.jabber.org/streams' xmlns='jabber:client'>" + iq).utf8))
    guard case .element(let node) = frames.last else { throw XMPPIQError.malformedResponse }
    return node
}

// A set replaces the stored lists (XEP-0441 §2.1).
@Test func changingTheArchiveDefaultSendsBothListsBackUnchanged() throws {
    let lists = "<always><jid>Romeo@Montague.lit</jid><jid>a&amp;b@example.org</jid></always><never><jid>montague.lit</jid></never>"
    var preferences = try XMPPArchivePreferences(result: result("<prefs xmlns='urn:xmpp:mam:2' default='roster'>\(lists)</prefs>"))
    #expect(preferences == XMPPArchivePreferences(standard: .roster, always: ["Romeo@Montague.lit", "a&b@example.org"], never: ["montague.lit"]))
    preferences.standard = .always
    #expect(preferences.xml == "<prefs xmlns='urn:xmpp:mam:2' default='always'>\(lists)</prefs>")
}

@Test func archivePreferencesThatCouldNotBeSentBackAreRefused() throws {
    for prefs in ["", "<prefs xmlns='urn:xmpp:mam:2'/>", "<prefs xmlns='urn:xmpp:mam:2' default='sometimes'/>",
                  "<prefs xmlns='urn:xmpp:mam:2' default='never'><always><jid/></always></prefs>",
                  "<prefs xmlns='urn:xmpp:mam:2' default='never'><always><group>friends</group></always></prefs>",
                  "<prefs xmlns='urn:xmpp:mam:2' default='never'><always/><always/></prefs>",
                  "<prefs xmlns='urn:xmpp:mam:2' default='never'><always/><sometimes/></prefs>"] {
        #expect(throws: XMPPIQError.malformedResponse, "\(prefs)") { try XMPPArchivePreferences(result: result(prefs)) }
    }
    #expect(try XMPPArchivePreferences(result: result("<prefs xmlns='urn:xmpp:mam:2' default='always'/>")) == XMPPArchivePreferences(standard: .always))
}

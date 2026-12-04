import Foundation
import Testing
@testable import XMPPProtocol

struct RoomDetailsTests {
    private func name(_ text: String) throws -> String {
        var parser = XMLStreamFramer()
        let identity = "<identity category='conference' type='text' name='\(text)'/>"
        let frames = try parser.feed(Data(("<stream:stream xmlns:stream='http://etherx.jabber.org/streams' xmlns='jabber:client'>"
            + "<iq from='r@rooms.localhost'><query xmlns='\(GroupChatWire.disco)'>\(identity)</query></iq>").utf8))
        guard case .element(let reply) = frames.last else { throw XMPPIQError.malformedResponse }
        return XMPPRoomDetails.name(reply)
    }

    @Test func aNameIsOneShortVisibleLineAndNeverAnAddress() throws {
        #expect(try name(" Trail&#10;\tcrew 👩‍👩‍👧 ") == "Trail crew 👩‍👩‍👧")
        #expect(try name("\u{202E}Trail\u{200B} crew\u{FEFF}") == "Trail crew")
        for hidden in ["", " ", "\u{200B}\u{2060}", "\u{3164}", "\u{2800}", "bob@example.org", "Bob &lt;bob@example.org&gt;",
                       "bob@\u{FE0F}example.org", "bob\u{FF20}example.org", "bob@\u{301}example.org"] {
            #expect(try name(hidden).isEmpty)
        }
        #expect(try name(String(repeating: "a", count: 81)) == String(repeating: "a", count: 80) + "…")
        #expect(try name("Meet @ noon") == "Meet @ noon")
        #expect(try name("ab" + String(repeating: "\u{301}", count: 500)) == "ab" + String(repeating: "\u{301}", count: 4))
    }
}

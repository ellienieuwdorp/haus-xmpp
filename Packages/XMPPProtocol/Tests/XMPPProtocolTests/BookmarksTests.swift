import Foundation
import Testing
@testable import XMPPProtocol

// XEP-0402 1.2.0 (accessed 2026-12-04): node urn:xmpp:bookmarks:1, item id = room JID.
@Suite(.serialized)
struct BookmarksTests {
    private static let account = "alice@localhost", room = "orchard@rooms.localhost"

    private static func node(_ xml: String) throws -> XMPPProtocol.XMLNode {
        var parser = XMLStreamFramer()
        let frames = try parser.feed(Data(("<stream:stream xmlns:stream='http://etherx.jabber.org/streams' xmlns='jabber:client'>" + xml).utf8))
        guard case .element(let node) = frames.last else { throw XMPPIQError.malformedResponse }
        return node
    }

    private static func item(_ id: String, _ attributes: String = "autojoin='true'", _ content: String = "") -> String {
        "<item id='\(id)'><conference xmlns='\(Bookmarks.node)' \(attributes)>\(content)</conference></item>"
    }

    @Test func anEntryIsFollowedOnlyWhenItIsClearWhatItAsksFor() throws {
        let items = Self.item(Self.room, "name='Anything' autojoin='1'", "<nick>Ali</nick><extensions><other xmlns='urn:x'/></extensions>")
            + Self.item("locked@rooms.localhost", "autojoin='true'", "<password>secret</password>")
            + Self.item("left@rooms.localhost", "")
            + "<item id='odd@rooms.localhost'><other xmlns='urn:x'/></item>"
            // Not a room address, or not in the spelling an entry is asked for by.
            + Self.item("rooms.localhost") + Self.item("Orchard@rooms.localhost") + Self.item(Self.room + "/nick") + Self.item("a b@rooms.localhost")
        let result = try Self.node("<iq type='result'><pubsub xmlns='\(OMEMOWire.pubsub)'><items node='\(Bookmarks.node)'>\(items)</items></pubsub></iq>")
        #expect(try Bookmarks.entries(fromResult: result) == [
            XMPPBookmark(room: Self.room, autojoin: true, nickname: "Ali"),
            XMPPBookmark(room: "locked@rooms.localhost", autojoin: nil),
            XMPPBookmark(room: "left@rooms.localhost", autojoin: false),
            XMPPBookmark(room: "odd@rooms.localhost", autojoin: nil)
        ])
    }

    @Test func onlyTheAccountItselfChangesItsList() throws {
        func event(from: String, _ content: String) throws -> [XMPPBookmark]? {
            Bookmarks.event(try Self.node("<message from='\(from)' type='headline'><event xmlns='\(OMEMOWire.eventNamespace)'>\(content)</event></message>"),
                            account: Self.account)
        }
        let retracted = "<items node='\(Bookmarks.node)'><retract id='\(Self.room)'/></items>"
        #expect(try event(from: Self.account, retracted) == [XMPPBookmark(room: Self.room, autojoin: false)])
        for sender in ["mallory@localhost", Self.account + "/phone", "localhost"] { #expect(try event(from: sender, retracted) == nil) }
        // Clearing or deleting the list is no word about any room.
        for emptied in ["purge", "delete"] { #expect(try event(from: Self.account, "<\(emptied) node='\(Bookmarks.node)'/>") == nil) }
    }

    // A server that ignores publish options would show the new list to every contact.
    @Test func aBookmarkIsPublishedPrivatelyOrNotAtAll() async throws {
        let server = try await LoopbackServer.start(), client = server.client()
        defer { Task { await server.stop() } }
        async let online: Void = server.connect(client)
        try await server.authenticate(features: "")
        let bind = try await server.next()
        let jid = "<jid>\(Self.account)/r</jid>"
        try await server.send("<iq type='result' id='\(bind.attributes["id"] ?? "")'><bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'>\(jid)</bind></iq>")
        #expect(try await server.next().name == "presence")
        try await online

        func reply(to iq: XMPPProtocol.XMLNode, type: String = "result", _ content: String = "") async throws {
            try await server.send("<iq type='\(type)' id='\(iq.attributes["id"] ?? "")'>\(content)</iq>")
        }
        func answerFeatures(_ features: String) async throws {
            let query = try await server.next()
            #expect(query.child("query", namespace: GroupChatWire.disco) != nil)
            try await reply(to: query, "<query xmlns='\(GroupChatWire.disco)'>\(features)</query>")
        }
        async let refused = client.publishBookmark(room: Self.room, nickname: "Ali")
        try await answerFeatures("")
        #expect(try await !refused)

        async let published = client.publishBookmark(room: Self.room, nickname: "Ali")
        try await answerFeatures("<feature var='\(PushNotifications.publishOptionsForm)'/>")
        // A list another client created with other options is made private before anything is added.
        let first = try await server.next()
        try await reply(to: first, type: "error", "<error type='cancel'><conflict xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error>")
        let configured = try await server.next()
        #expect(configured.child("pubsub", namespace: Bookmarks.owner)?.child("configure", namespace: Bookmarks.owner) != nil)
        try await reply(to: configured)
        let second = try await server.next()
        #expect(second.child("pubsub", namespace: OMEMOWire.pubsub) == first.child("pubsub", namespace: OMEMOWire.pubsub))
        try await reply(to: second)
        #expect(try await published)
        for form in [Bookmarks.publishXML(room: Self.room, nickname: "Ali"), Bookmarks.configureXML] {
            #expect(form.contains("<field var='pubsub#access_model'><value>whitelist</value></field>"))
        }
        await client.disconnect()
    }
}

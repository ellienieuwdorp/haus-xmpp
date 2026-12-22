import Foundation
import Testing
@testable import XMPPProtocol

// Messages an occupant sends us through a room (XEP-0045 §7.5), through `XMPPClient`'s own socket against
// `LoopbackServer`.
@Suite(.serialized)
struct RoomPrivateMessageTests {
    private actor Persistence: XMPPStreamManagementPersistence {
        let rooms: Set<String>
        var value: XMPPStreamManagementSnapshot?
        init(rooms: Set<String>) { self.rooms = rooms }
        func load() -> XMPPStreamManagementSnapshot? { value }
        func save(_ snapshot: XMPPStreamManagementSnapshot, expectedRevision: Int?, acknowledgedMessageIDs: [String]) { value = snapshot }
        func knownRooms() -> Set<String> { rooms }
    }

    private static let room = "room@rooms.localhost", alice = "alice@localhost", bob = "bob@localhost"
    private static let reaction = "<reactions xmlns='urn:xmpp:reactions:0' id='w'><reaction>👍</reaction></reactions>"
    private static let retraction = "<retract xmlns='urn:xmpp:message-retract:1' id='w'/>"
    private static let receipt = "<received xmlns='urn:xmpp:receipts' id='w'/>"
    private static let typing = "<composing xmlns='\(XMPPChatState.namespace)'/>"

    private static func message(_ id: String, from: String, to: String = "alice@localhost/r", type: String = "chat", _ content: String) -> String {
        "<message xmlns='jabber:client' from='\(from)' to='\(to)' type='\(type)' id='\(id)'>\(content)</message>"
    }
    private static func encrypted(_ id: String, from: String) throws -> String {
        let envelope = XMPPOMEMOEnvelope(profile: .modern, senderDeviceID: 7,
                                         keys: [.init(recipientJID: alice, deviceID: 9, keyExchange: false, data: Data([1]))], payload: Data([2]))
        return try OMEMOWire.messageXML(to: alice, envelope: envelope, id: id)
            .replacingOccurrences(of: "<message to='\(alice)'", with: "<message xmlns='jabber:client' from='\(from)' to='\(alice)/r'")
    }
    private static func carbon(_ direction: String, _ message: String) -> String {
        "<message from='\(alice)' to='\(alice)/r'><\(direction) xmlns='urn:xmpp:carbons:2'>"
            + "<forwarded xmlns='urn:xmpp:forward:0'>\(message)</forwarded></\(direction)></message>"
    }
    private static let end = message("end", from: bob + "/phone", "<body>end</body>")

    // Everything a room must not bring into a chat: from an occupant, sent to one by our other device, or in the room's
    // own name.
    private static func refused() throws -> [String] {
        try [encrypted("pm", from: room + "/bob"), encrypted("room", from: room)]
            + [reaction, retraction, receipt, "<body>hi</body>" + typing].map { message("pm", from: room + "/bob", $0) }
            + [reaction, retraction, receipt].map { message("own", from: alice + "/tablet", to: room + "/bob", $0) }
            + [reaction, retraction, receipt].map { message("room", from: room, $0) }
    }
    private static let bounce = message("bounced", from: room + "/bob", type: "error",
                                        "<error type='cancel'><item-not-found xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error>")
    private static let invitation = message("invitation", from: room, type: "normal", "<body>Join us</body>")

    private func online(rooms: Set<String>) async throws -> (LoopbackServer, XMPPClient, AsyncStream<XMPPEvent>.Iterator) {
        let server = try await LoopbackServer.start()
        let client = server.client()
        try await client.configureStreamManagement(persistence: Persistence(rooms: rooms))
        var events = client.events.makeAsyncIterator()
        async let connected: Void = server.connect(client)
        try await server.authenticate()
        let bind = try await server.next()
        let jid = "<bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'><jid>\(Self.alice)/r</jid></bind>"
        try await server.send("<iq type='result' id='\(bind.attributes["id"] ?? "")'>\(jid)</iq>")
        #expect(try await server.next().name == "enable")
        try await server.send("<enabled xmlns='urn:xmpp:sm:3' id='s' resume='true'/>")
        #expect(try await server.next().name == "presence")
        try await connected
        while let event = await events.next() { if case .state(.online) = event { break } }
        return (server, client, events)
    }

    // What the client made of the stanzas before `end`, without the acknowledgement barriers.
    private func collect(_ iterator: inout AsyncStream<XMPPEvent>.Iterator) async -> [XMPPEvent] {
        var seen: [XMPPEvent] = []
        while let event = await iterator.next() {
            if case .message(let message) = event, message.id == "end" { break }
            if case .streamManagementBarrier = event { continue }
            seen.append(event)
        }
        return seen
    }

    // The room is not joined on this connection: only the rooms saved earlier say that it is one.
    @Test func aSavedRoomBringsNothingIntoAChatLiveOrInCarbons() async throws {
        let (server, client, iterator) = try await online(rooms: [Self.room])
        var events = iterator
        let refused = try Self.refused()
        let carbons = refused.map { Self.carbon($0.contains("from='\(Self.alice)") ? "sent" : "received", $0) }
        try await server.send((refused.filter { !$0.contains("from='\(Self.alice)") } + carbons).joined()
            + Self.bounce + Self.invitation + Self.end)
        let seen = await collect(&events)
        #expect(seen.count == 2, "\(seen)")
        #expect(seen.contains { if case .messageError(let error) = $0 { error.id == "bounced" } else { false } })
        #expect(seen.contains { if case .message(let message) = $0 { message.id == "invitation" } else { false } })
        await client.disconnect()
        await server.stop()
    }

    @Test func aSavedRoomBringsNothingIntoAChatFromOurArchive() async throws {
        let (server, client, _) = try await online(rooms: [Self.room])
        async let fetched = client.fetchArchivePage(.after(nil))
        let request = try await server.next()
        let queryID = request.child("query", namespace: ArchiveQuery.namespace)?.attributes["queryid"] ?? ""
        let refused = try Self.refused()
        let entries = refused + [Self.bounce, Self.invitation, Self.message("direct", from: Self.bob + "/phone", Self.reaction)]
        for (index, inner) in entries.enumerated() {
            let delay = "<delay xmlns='urn:xmpp:delay' stamp='2026-09-01T10:00:00Z'/>"
            try await server.send("<message to='\(Self.alice)/r'><result xmlns='\(ArchiveQuery.namespace)' queryid='\(queryID)' id='\(index)'>"
                + "<forwarded xmlns='urn:xmpp:forward:0'>\(delay)\(inner)</forwarded></result></message>")
        }
        try await server.send("<iq type='result' id='\(request.attributes["id"] ?? "")'><fin xmlns='\(ArchiveQuery.namespace)' complete='true'>"
            + "<set xmlns='\(ArchiveQuery.resultSetNamespace)'><first>0</first><last>\(entries.count - 1)</last></set></fin></iq>")
        // Every entry keeps its archive position.
        let messages = try await fetched.messages
        #expect(messages.count == entries.count)
        for entry in messages.prefix(refused.count) {
            #expect(entry.message == nil && entry.encryptedMessage == nil && entry.reaction == nil && entry.retraction == nil
                && entry.receipt == nil && entry.rejectedContent == nil, "\(entry)")
        }
        #expect(messages.suffix(3).first?.messageError?.id == "bounced")
        #expect(messages.suffix(2).first?.message?.id == "invitation")
        #expect(messages.last?.reaction?.from == Self.bob + "/phone")
        await client.disconnect()
        await server.stop()
    }

    // A members-only room owned by alice, or no room at all. A read's four queries are taken before the first answer: one
    // that fails the read cancels those not yet written.
    private func answerMembershipRead(_ server: LoopbackServer, of address: String) async throws {
        var queries: [XMPPProtocol.XMLNode] = []
        for _ in 0..<4 { queries.append(try await server.next()) }
        for query in queries {
            let isDisco = query.child("query", namespace: GroupChatWire.disco) != nil
            let features = address == Self.room ? ["muc_nonanonymous", "muc_membersonly", "urn:xmpp:sid:0"] : []
            let affiliation = query.child("query", namespace: GroupChatWire.admin)?.child("item", namespace: GroupChatWire.admin)?.attributes["affiliation"]
            let item = affiliation == "owner" ? "<item affiliation='owner' jid='\(Self.alice)'/>" : ""
            let content = isDisco ? features.map { "<feature var='\($0)'/>" }.joined() : item
            try await server.send("<iq type='result' from='\(address)' id='\(query.attributes["id"] ?? "")'>"
                + "<query xmlns='\(isDisco ? GroupChatWire.disco : GroupChatWire.admin)'>\(content)</query></iq>")
        }
    }

    // A room counts from the membership read that comes before the join. An address that fails it may be a contact's,
    // typed by mistake, and its messages must still arrive.
    @Test func aRoomBeingJoinedCountsAndAContactsAddressNeverDoes() async throws {
        let (server, client, iterator) = try await online(rooms: [])
        var events = iterator
        for address in [Self.bob, Self.room] {
            let joining = Task { try await client.joinGroupRoom(address, nickname: "alice") }
            for _ in 0..<(address == Self.room ? 2 : 1) { try await answerMembershipRead(server, of: address) }
            if address == Self.room {
                // Our join is on its way; the room has not answered.
                #expect(try await server.next().name == "presence")
                _ = try await joining.value
            } else {
                await #expect(throws: XMPPGroupError.unsupportedRoom) { _ = try await joining.value }
            }
        }
        try await server.send(Self.message("pm", from: Self.room + "/bob", Self.reaction)
            + Self.message("direct", from: Self.bob + "/phone", Self.reaction) + Self.end)
        let seen = await collect(&events)
        #expect(seen.compactMap { if case .reaction(let reaction) = $0 { reaction.from } else { nil } } == [Self.bob + "/phone"])
        await client.disconnect()
        await server.stop()
    }
}

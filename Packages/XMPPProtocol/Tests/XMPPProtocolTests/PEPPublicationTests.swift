import Foundation
import Testing
@testable import XMPPProtocol

// Answers each request in turn with a refusal, or nil for success.
private actor Server {
    private var answers: [String?]
    private(set) var requests: [String] = []
    init(_ answers: [String?]) { self.answers = answers }

    func receive(_ xml: String) throws {
        requests.append(xml)
        if let condition = answers.isEmpty ? nil : answers.removeFirst() { throw XMPPIQError.stanza(condition: condition) }
    }

    // Each request's kind, with the options it names.
    var log: [String] {
        requests.map { xml in
            let options = ["access_model", "persist_items", "max_items"].filter { xml.contains("pubsub#\($0)'") }
            return (xml.contains("<create") ? "create " : xml.contains("<configure") ? "configure " : "publish ") + options.joined(separator: ",")
        }
    }
}

private let all = "access_model,persist_items,max_items"
private let bundle = PEPPublication(node: "bundles", item: "<item id='7'/>", access: .open, holdsMany: true)
private let list = PEPPublication(node: "devices", item: "<item id='current'/>", access: .open)

@Test(arguments: ["conflict", "resource-constraint", "bad-request"])
func aRefusedPublishConfiguresTheNodeAndPublishesOnceMore(condition: String) async throws {
    let server = Server([condition])
    try await bundle.publish { try await server.receive($0) }
    #expect(await server.log == ["publish \(all)", "configure \(all)", "publish access_model"])
    let last = try #require(await server.requests.last)
    #expect(last.contains("pubsub#access_model'><value>open<"))
}

@Test func aSecondRefusalEndsThePublish() async throws {
    let server = Server(["conflict", nil, "conflict"])
    await #expect(throws: XMPPIQError.stanza(condition: "conflict")) { try await bundle.publish { try await server.receive($0) } }
    #expect(await server.requests.count == 3)
}

// Other devices' bundles share the node, and one that a publish makes keeps a single item.
@Test func aMissingNodeIsCreatedWithItsOptionsBeforeThePublish() async throws {
    let server = Server(["resource-constraint", "item-not-found"])
    try await bundle.publish { try await server.receive($0) }
    #expect(await server.log == ["publish \(all)", "configure \(all)", "create \(all)", "publish access_model"])
    let raced = Server(["resource-constraint", "item-not-found", "conflict"])
    try await bundle.publish { try await raced.receive($0) }
    #expect(await raced.log.suffix(2) == ["configure \(all)", "publish access_model"])
}

@Test func aServerThatRefusesMaxGetsANumber() async throws {
    let server = Server(["bad-request", "bad-request"])
    try await bundle.publish { try await server.receive($0) }
    #expect(await server.log == ["publish \(all)", "configure \(all)", "configure \(all)", "publish access_model"])
    #expect(await server.requests.map { $0.contains("max_items'><value>255<") } == [false, false, true, false])
}

@Test func aNodeThatCannotHoldSeveralItemsIsNotPublishedTo() async throws {
    let server = Server(["conflict", "not-acceptable", "not-acceptable"])
    await #expect(throws: XMPPIQError.stanza(condition: "not-acceptable")) { try await bundle.publish { try await server.receive($0) } }
    #expect(await server.requests.count == 3)
    let single = Server(["conflict", "forbidden"])
    try await list.publish { try await single.receive($0) }
    #expect(await single.log.last == "publish access_model")
}

@Test func aListPublishedAfterARefusalIsReadAgain() async throws {
    let server = Server(["conflict"])
    try await list.publish(latestItem: { "<item id='newer'/>" }, send: { try await server.receive($0) })
    #expect(await server.requests.map { $0.contains("newer") } == [false, false, true])
}

@Suite(.serialized)
struct PEPPublicationWireTests {
    private func online(_ client: XMPPClient, on server: LoopbackServer) async throws {
        async let online: Void = server.connect(client)
        try await server.authenticate(features: "")
        let bind = try await server.next()
        let bound = "<bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'><jid>alice@localhost/haus-r1</jid></bind>"
        try await server.send("<iq type='result' id='\(bind.attributes["id"] ?? "")'>\(bound)</iq>")
        #expect(try await server.next().name == "presence")
        try await online
    }

    // The next request, answered with `payload`; a refusal names its condition.
    private func answer(_ server: LoopbackServer, _ payload: String = "", refusing condition: String? = nil) async throws -> XMPPProtocol.XMLNode {
        let request = try await server.next()
        let refusal = condition.map { "<error type='cancel'><\($0) xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error>" }
        try await server.send("<iq type='\(refusal == nil ? "result" : "error")' id='\(request.attributes["id"] ?? "")'>\(refusal ?? payload)</iq>")
        return request
    }

    private func devices(in request: XMPPProtocol.XMLNode) throws -> [UInt32] {
        let publish = try #require(request.children.first?.children.first { $0.name == "publish" })
        return try OMEMOWire.parseDevices(publish.children[0].children[0], profile: .legacy)
    }

    // While the node was being configured another client added 9 and removed 7; this publish removes 5.
    @Test func changesMadeToTheListMeanwhileStay() async throws {
        let server = try await LoopbackServer.start()
        let client = server.client()
        try await online(client, on: server)
        async let published: Void = client.publishOMEMODevices([3, 7], replacing: [3, 5, 7], profile: .legacy)
        #expect(try devices(in: await answer(server, refusing: "conflict")) == [3, 7])
        _ = try await answer(server)
        let list = try OMEMOWire.devicesXML([3, 5, 9], profile: .legacy)
        let items = "<items node='\(XMPPOMEMOProfile.legacy.devicesNode)'><item id='current'>\(list)</item></items>"
        _ = try await answer(server, "<pubsub xmlns='\(OMEMOWire.pubsub)'>\(items)</pubsub>")
        #expect(try devices(in: await answer(server)) == [3, 9])
        try await published
        await client.disconnect()
        await server.stop()
    }
}

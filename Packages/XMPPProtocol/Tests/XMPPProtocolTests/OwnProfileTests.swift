import Foundation
import Testing
@testable import XMPPProtocol

private typealias Node = XMPPProtocol.XMLNode

@Suite(.serialized)
struct OwnProfileTests {
    private let png = Data("picture".utf8)

    // Answers everything the client asks while `change` runs; `refused` nodes refuse a publish until they are configured.
    private func requests(server name: String, version: String = "", features: [String], vcard: String = "", refusing refused: Set<String> = [],
                          while change: @escaping @Sendable (XMPPClient) async throws -> Void) async throws -> (sent: [Node], error: (any Error)?) {
        let server = try await LoopbackServer.start(), client = server.client()
        async let online: Void = server.connect(client)
        try await server.authenticate(features: "")
        let bind = try await server.next()
        let bound = "<bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'><jid>alice@localhost/haus-r1</jid></bind>"
        try await server.send("<iq type='result' id='\(bind.attributes["id"] ?? "")'>\(bound)</iq>")
        _ = try await server.next()
        try await online
        let changed = Task { () -> (any Error)? in
            var failure: (any Error)?
            do { try await change(client) } catch { failure = error }
            await client.disconnect()
            return failure
        }
        var sent: [Node] = [], refused = refused
        while let request = try? await server.next() {
            guard let id = request.attributes["id"], let payload = request.children.first else { continue }
            var answer = ""
            if payload.namespace == "jabber:iq:version" {
                answer = "<query xmlns='jabber:iq:version'><name>\(version)</name></query>"
            } else if payload.name == "query" {
                let identity = request.attributes["to"] == LoopbackServer.domain ? "<identity category='server' type='im' name='\(name)'/>" : ""
                answer = "<query xmlns='\(payload.namespace)'>\(identity)"
                    + features.map { "<feature var='\($0)'/>" }.joined() + "</query>"
            } else if payload.name == "vCard", request.attributes["type"] == "get" {
                answer = "<vCard xmlns='vcard-temp'>\(vcard)</vCard>"
            } else {
                sent.append(payload)
            }
            let node = payload.children.first?.attributes["node"] ?? ""
            if payload.children.first?.name == "configure" { refused.remove(node) }
            if payload.children.first?.name == "publish", refused.contains(node) {
                let error = "<error type='cancel'><conflict xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error>"
                try await server.send("<iq type='error' id='\(id)'>\(error)</iq>")
            } else {
                try await server.send("<iq type='result' id='\(id)'>\(answer)</iq>")
            }
        }
        let failure = await changed.value
        await server.stop()
        return (sent, failure)
    }

    private func steps(_ sent: [Node]) -> [String] {
        sent.map { "\($0.children.first?.name ?? "") \($0.children.first?.attributes["node"] ?? "")" }
    }

    // ejabberd copies a picture into the vCard, which anyone may read.
    @Test(arguments: [("ejabberd", [ProfileWire.publishOptions, ProfileWire.vcardConversion]), ("Prosody", [ProfileWire.vcardConversion])])
    func aServerThatWouldShowThePictureToEveryoneGetsNothing(server: String, features: [String]) async throws {
        let png = png
        let result = try await requests(server: server, features: features) { try await $0.publishPicture(png, side: 1) }
        #expect(result.error as? XMPPProfileError == .visibleToEveryone)
        #expect(result.sent.isEmpty)
    }

    @Test func aPictureGoesToContactsOnlyAndAnOpenNodeIsClosedFirst() async throws {
        let png = png
        let result = try await requests(server: "Renamed", version: "Prosody", features: [ProfileWire.publishOptions, ProfileWire.vcardConversion],
                                        refusing: [AvatarWire.dataNode]) { try await $0.publishPicture(png, side: 1) }
        #expect(result.error == nil)
        #expect(steps(result.sent) == ["publish \(AvatarWire.dataNode)", "configure \(AvatarWire.dataNode)", "publish \(AvatarWire.dataNode)",
                                       "publish \(AvatarWire.metadataNode)"])
        func access(_ node: Node) -> [String] {
            node.attributes["var"] == "pubsub#access_model" ? node.children.map(\.text) : node.children.flatMap(access)
        }
        #expect(result.sent.map(access) == Array(repeating: ["presence"], count: 4))
    }

    @Test func removingThePictureAlsoTakesItOutOfAVCardTheServerDoesNotConvert() async throws {
        let vcard = "<FN>Alice &amp; co</FN><PHOTO><TYPE>image/png</TYPE></PHOTO><N><GIVEN>Alice</GIVEN></N>"
        let result = try await requests(server: "Other", features: [ProfileWire.publishOptions], vcard: vcard) { try await $0.removePicture() }
        #expect(result.error == nil)
        #expect(steps(result.sent) == ["delete \(AvatarWire.dataNode)", "FN ", "publish \(AvatarWire.metadataNode)"])
        #expect(result.sent.dropFirst().first?.children.map(\.name) == ["FN", "N"])
        #expect(result.sent.dropFirst().first?.children.first?.text == "Alice & co")
    }
}

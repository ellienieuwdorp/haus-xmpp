import Foundation

public enum XMPPProfileError: Error, Equatable {
    /// The server cannot keep what it was asked to publish to the account's contacts.
    case visibleToEveryone
    case invalidPicture
}

// The account's own picture (XEP-0084) and name (XEP-0172). Nothing here publishes by itself, so two devices never
// answer each other's changes.
enum ProfileWire {
    static let nickNode = "http://jabber.org/protocol/nick"
    static let publishOptions = "http://jabber.org/protocol/pubsub#publish-options"
    static let vcardConversion = "urn:xmpp:pep-vcard-conversion:0"
    static let maximumNameLength = 128

    // A server that converts pictures (XEP-0398) copies them into the vCard, which anyone may read. Only Prosody is known
    // to answer vCard requests from the PEP nodes, with their access model.
    static func isProsody(_ server: XMLNode) -> Bool {
        server.children.contains { $0.name == "identity" && $0.attributes["category"] == "server" && $0.attributes["name"] == "Prosody" }
    }

    static func nick(_ name: String) -> String { "<nick xmlns='\(nickNode)'>\(xmlEscaped(name))</nick>" }

    static func name(_ text: String) -> String? {
        let valid = String(String.UnicodeScalarView(text.unicodeScalars.filter { MessageContent.validXMLText(String($0)) }))
        let name = valid.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return name.isEmpty ? nil : String(name.prefix(maximumNameLength))
    }

    static func event(_ message: XMLNode) -> XMPPEvent? {
        if let update = XMPPClient.avatarUpdate(message) { return .avatarMetadata(owner: update.owner, metadata: update.metadata) }
        return nameUpdate(message).map { .publishedName(owner: $0.owner, name: $0.name) }
    }

    // A retracted item and an empty name both mean that there is none.
    static func nameUpdate(_ message: XMLNode) -> (owner: String, name: String?)? {
        guard message.name == "message", message.namespace == "jabber:client", let owner = message.attributes["from"], OMEMOWire.bareJID(owner) == owner,
              let event = try? OMEMOWire.singleton(message, "event", OMEMOWire.eventNamespace),
              let items = try? OMEMOWire.singleton(event, "items", OMEMOWire.eventNamespace), items.attributes["node"] == nickNode,
              let change = items.children.first else { return nil }
        return (owner, change.child("nick", namespace: nickNode).flatMap { name($0.text) })
    }

    static func metadata(id: String, bytes: Int, side: Int) -> String {
        "<metadata xmlns='\(AvatarWire.metadataNode)'>"
            + "<info id='\(id)' type='image/png' bytes='\(bytes)' width='\(side)' height='\(side)'/></metadata>"
    }

    // Nil without a photo, so a vCard is rewritten only to take one out.
    static func vcardWithoutPhoto(_ vcard: XMLNode) -> String? {
        guard vcard.child("PHOTO", namespace: AvatarWire.vcardNamespace) != nil else { return nil }
        let kept = vcard.children.filter { $0.name != "PHOTO" }.map { xml($0, in: vcard.namespace) }.joined()
        return "<vCard xmlns='\(AvatarWire.vcardNamespace)'>\(kept)</vCard>"
    }

    private static func xml(_ node: XMLNode, in namespace: String) -> String {
        let own = node.namespace == namespace ? "" : " xmlns='\(xmlEscaped(node.namespace))'"
        // A prefixed attribute's declaration is not kept, and vCards have none.
        let attributes = node.attributes.filter { !$0.key.contains(":") && $0.key != "xmlns" }.sorted { $0.key < $1.key }
            .map { " \($0.key)='\(xmlEscaped($0.value))'" }.joined()
        let content = xmlEscaped(node.text) + node.children.map { xml($0, in: node.namespace) }.joined()
        return "<\(node.name)\(own)\(attributes)>\(content)</\(node.name)>"
    }
}

extension XMPPClient {
    /// Publishes a square PNG to contacts only. Throws `visibleToEveryone`, with nothing sent, when the server would show it
    /// to others too.
    public func publishPicture(_ png: Data, side: Int) async throws {
        guard !png.isEmpty, png.count <= AvatarWire.maximumBytes else { throw XMPPProfileError.invalidPicture }
        let token = generation
        let features = try await accountFeatures(on: token)
        guard features.all.contains(ProfileWire.publishOptions) else { throw XMPPProfileError.visibleToEveryone }
        if features.all.contains(ProfileWire.vcardConversion), !ProfileWire.isProsody(features.server) {
            guard try await reportsProsodyVersion() else { throw XMPPProfileError.visibleToEveryone }
        }
        let id = AvatarWire.hash(png)
        // XEP-0084 §3: contacts fetch the data as soon as the metadata names it.
        let data = "<data xmlns='\(AvatarWire.dataNode)'>\(png.base64EncodedString())</data>"
        try await publishToContacts(node: AvatarWire.dataNode, id: id, data, on: token)
        try await publishToContacts(node: AvatarWire.metadataNode, id: id, ProfileWire.metadata(id: id, bytes: png.count, side: side), on: token)
    }

    /// Deletes the picture from the server, also one another client published. The metadata goes last: until then every
    /// device still shows a picture to remove.
    public func removePicture() async throws {
        guard let account = OMEMOWire.bareJID(boundJID) else { throw XMPPClientError.notConnected }
        let token = generation
        let features = try await accountFeatures(on: token)
        do {
            try await sendProfile("<pubsub xmlns='\(OMEMOWire.pubsub)#owner'><delete node='\(AvatarWire.dataNode)'/></pubsub>", on: token)
        } catch XMPPIQError.stanza(condition: "item-not-found") {
            // Nothing was published there.
        }
        // A converting server takes it out of the vCard by itself, and Prosody's answer is made from these nodes.
        if !features.all.contains(ProfileWire.vcardConversion) { try await removeVCardPhoto(of: account, on: token) }
        try await sendProfile(publish(AvatarWire.metadataNode, "<metadata xmlns='\(AvatarWire.metadataNode)'/>"), on: token)
    }

    /// Publishes the name to contacts only; an empty one removes it.
    public func publishName(_ name: String) async throws {
        let token = generation
        guard let name = ProfileWire.name(name) else { return try await sendProfile(publish(ProfileWire.nickNode, ProfileWire.nick("")), on: token) }
        guard try await accountFeatures(on: token).all.contains(ProfileWire.publishOptions) else { throw XMPPProfileError.visibleToEveryone }
        try await publishToContacts(node: ProfileWire.nickNode, ProfileWire.nick(name), on: token)
    }

    /// The account's published name; nil when there is none.
    public func fetchOwnName() async throws -> String? {
        guard let account = OMEMOWire.bareJID(boundJID) else { throw XMPPClientError.notConnected }
        do {
            let request = "<pubsub xmlns='\(OMEMOWire.pubsub)'><items node='\(ProfileWire.nickNode)' max_items='1'/></pubsub>"
            let response = try await requestIQ(type: "get", to: account, payload: request)
            let items = try OMEMOWire.singleton(OMEMOWire.singleton(response, "pubsub", OMEMOWire.pubsub), "items", OMEMOWire.pubsub)
            return items.children.first?.child("nick", namespace: ProfileWire.nickNode).flatMap { ProfileWire.name($0.text) }
        } catch XMPPIQError.stanza(condition: "item-not-found") { return nil }
    }

    private func accountFeatures(on token: UUID) async throws -> (all: Set<String>, server: XMLNode) {
        guard let account = OMEMOWire.bareJID(boundJID) else { throw XMPPClientError.notConnected }
        let own = try await discoveryFeatures(for: account)
        let server = try await discoveryInfo(for: domain)
        guard generation == token else { throw XMPPClientError.connectionClosed }
        return (own.union(server.children("feature", namespace: server.namespace).compactMap { $0.attributes["var"] }), server)
    }

    // An operator can rename the server's identity, not what XEP-0092 answers.
    private func reportsProsodyVersion() async throws -> Bool {
        let version = "jabber:iq:version"
        do {
            let response = try await requestIQ(type: "get", to: domain, payload: "<query xmlns='\(version)'/>")
            return response.child("query", namespace: version)?.child("name", namespace: version)?.text == "Prosody"
        } catch XMPPIQError.stanza { return false }
    }

    private func removeVCardPhoto(of account: String, on token: UUID) async throws {
        let response: XMLNode
        do { response = try await requestIQ(type: "get", to: account, payload: "<vCard xmlns='\(AvatarWire.vcardNamespace)'/>") } catch XMPPIQError.stanza {
            return // no vCard, or a server without them
        }
        guard let vcard = response.child("vCard", namespace: AvatarWire.vcardNamespace), let kept = ProfileWire.vcardWithoutPhoto(vcard) else { return }
        try await sendProfile(kept, on: token)
    }

    private func publish(_ node: String, _ payload: String) -> String {
        "<pubsub xmlns='\(OMEMOWire.pubsub)'><publish node='\(node)'><item id='current'>\(payload)</item></publish></pubsub>"
    }

    // A node another client made open is reconfigured first; the publish itself still checks the access model.
    private func publishToContacts(node: String, id: String = "current", _ payload: String, on token: UUID) async throws {
        let publication = PEPPublication(node: node, item: "<item id='\(id)'>\(payload)</item>", access: .presence)
        do { try await publication.publish { try await self.sendProfile($0, on: token) } } catch XMPPIQError.stanza(condition: "conflict") {
            throw XMPPProfileError.visibleToEveryone
        }
    }

    // Every step belongs to the stream it began on: a later one may be another account's.
    private func sendProfile(_ xml: String, on token: UUID) async throws {
        guard generation == token else { throw XMPPClientError.connectionClosed }
        _ = try await requestIQ(type: "set", to: nil, payload: xml)
    }
}

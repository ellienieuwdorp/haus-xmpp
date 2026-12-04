import Foundation

/// A contact resource's availability (RFC 6121 §4) with its XEP-0319 idle time; `<show/>`, `<status/>` and priority
/// are ignored. Presence from our own other resources is kept.
public struct XMPPContactPresence: Sendable, Equatable {
    public let contact: String
    public let resource: String?
    public let available: Bool
    /// XEP-0319 `since`, only on an available presence.
    public let idleSince: Date?
    public init(contact: String, resource: String?, available: Bool, idleSince: Date? = nil) {
        self.contact = contact; self.resource = resource; self.available = available; self.idleSince = idleSince
    }
}

/// RFC 6121 §3 subscription presence types.
public enum XMPPSubscriptionRequest: String, Sendable, Equatable, CaseIterable {
    case subscribe, subscribed, unsubscribe, unsubscribed
}

/// From a contact's bare address.
public struct XMPPSubscriptionEvent: Sendable, Equatable {
    public let from: String
    public let kind: XMPPSubscriptionRequest
    public init(from: String, kind: XMPPSubscriptionRequest) { self.from = from; self.kind = kind }
}

/// One RFC 6121 §2.1.2 roster item. `askPending` is `ask='subscribe'`: our request awaits the contact.
public struct XMPPRosterItem: Sendable, Equatable {
    public enum Subscription: String, Sendable, Equatable, CaseIterable { case none, to, from, both, remove }
    public let jid: String
    public let subscription: Subscription
    public let askPending: Bool
    /// What the account calls this contact.
    public let name: String?
    public init(jid: String, subscription: Subscription, askPending: Bool = false, name: String? = nil) {
        self.jid = jid; self.subscription = subscription; self.askPending = askPending; self.name = name
    }
}

enum PresenceWire {
    static let rosterNamespace = "jabber:iq:roster"
    static let lastActivityNamespace = "jabber:iq:last"
    static let idleNamespace = "urn:xmpp:idle:1"
    static let maximumRosterItems = 10_000

    // A non-room presence addressed to us. Errors, probes and unknown types are dropped.
    static func event(_ node: XMLNode, accountBareJID: String, accountFullJID: String, rooms: Set<String>) -> XMPPEvent? {
        guard node.name == "presence", node.namespace == "jabber:client",
              let from = node.attributes["from"], let bare = OMEMOWire.bareJID(from), !rooms.contains(bare) else { return nil }
        if let to = node.attributes["to"], to != accountBareJID, to != accountFullJID { return nil }
        let type = node.attributes["type"]
        if let type, let kind = XMPPSubscriptionRequest(rawValue: type) {
            return .subscription(XMPPSubscriptionEvent(from: bare, kind: kind))
        }
        guard type == nil || type == "unavailable" else { return nil }
        let resource = from.count > bare.count + 1 ? String(from.dropFirst(bare.count + 1)) : nil
        guard from == bare || from.hasPrefix(bare + "/") && resource != nil else { return nil }
        let available = type == nil
        var idleSince: Date?
        if available, let idle = try? OMEMOWire.singleton(node, "idle", idleNamespace), let since = idle.attributes["since"] {
            idleSince = ArchiveQuery.timestamp(since)
        }
        return .contactPresence(XMPPContactPresence(contact: bare, resource: resource, available: available, idleSince: idleSince))
    }

    // XEP-0172 §4.1: only a request carries the name.
    static func subscriptionXML(_ kind: XMPPSubscriptionRequest, to bare: String, name: String? = nil) throws -> String {
        guard OMEMOWire.bareJID(bare) == bare, MessageContent.validXMLText(bare) else { throw XMPPClientError.invalidConfiguration }
        let nick = kind == .subscribe ? name.flatMap(ProfileWire.name).map(ProfileWire.nick) : nil
        return "<presence to='\(xmlEscaped(bare))' type='\(kind.rawValue)'" + (nick.map { ">\($0)</presence>" } ?? "/>")
    }

    static func probeXML(to bare: String) throws -> String {
        guard OMEMOWire.bareJID(bare) == bare, MessageContent.validXMLText(bare) else { throw XMPPClientError.invalidConfiguration }
        return "<presence to='\(xmlEscaped(bare))' type='probe'/>"
    }

    // Items that are not bare user addresses or carry an unknown subscription are skipped, not fatal.
    static func rosterItems(_ query: XMLNode) throws -> [XMPPRosterItem] {
        guard query.name == "query", query.namespace == rosterNamespace else { throw XMPPIQError.malformedResponse }
        let items = query.children.filter { $0.name == "item" && $0.namespace == rosterNamespace }
        guard items.count <= maximumRosterItems else { throw XMPPIQError.malformedResponse }
        return items.compactMap { item in
            guard let raw = item.attributes["jid"], !raw.contains("/"), let jid = OMEMOWire.bareJID(raw),
                  let subscription = XMPPRosterItem.Subscription(rawValue: item.attributes["subscription"] ?? "none") else { return nil }
            return XMPPRosterItem(jid: jid, subscription: subscription, askPending: item.attributes["ask"] == "subscribe",
                                  name: item.attributes["name"].flatMap(ProfileWire.name))
        }
    }

    // RFC 6121 §2.1.3: a server may omit the query when the roster is empty.
    static func rosterResult(_ response: XMLNode) throws -> [XMPPRosterItem] {
        let queries = response.children.filter { $0.name == "query" && $0.namespace == rosterNamespace }
        if queries.isEmpty, response.children.isEmpty { return [] }
        guard queries.count == 1 else { throw XMPPIQError.malformedResponse }
        return try rosterItems(queries[0])
    }

    // RFC 6121 §2.1.6: a push is legitimate only without `from` or from our own bare address, with exactly one item.
    static func rosterPush(_ node: XMLNode, accountBareJID: String) -> XMPPRosterItem? {
        guard node.name == "iq", node.namespace == "jabber:client", node.attributes["type"] == "set",
              node.attributes["from"] == nil || node.attributes["from"] == accountBareJID,
              node.children.count == 1, let query = node.child("query", namespace: rosterNamespace),
              query.children.count == 1, let items = try? rosterItems(query), items.count == 1 else { return nil }
        return items[0]
    }

    static func lastActivitySeconds(_ response: XMLNode) throws -> Int {
        let query = try OMEMOWire.singleton(response, "query", lastActivityNamespace)
        guard let text = query.attributes["seconds"], !text.isEmpty, text.utf8.count <= 12,
              text.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = Int(text) else { throw XMPPIQError.malformedResponse }
        return seconds
    }

    // disco#info, ping, XEP-0012 to our full address while sharing is on; otherwise `service-unavailable`.
    static func inlineResponse(_ node: XMLNode, accountFullJID: String, sharesLastActivity: Bool) -> String? {
        guard node.name == "iq", node.namespace == "jabber:client",
              ["get", "set"].contains(node.attributes["type"] ?? ""), let id = node.attributes["id"] else { return nil }
        let to = node.attributes["from"].map { " to='\(xmlEscaped($0))'" } ?? ""
        let get = node.attributes["type"] == "get" && node.children.count == 1
        if get, let query = node.child("query", namespace: "http://jabber.org/protocol/disco#info") {
            return "<iq type='result' id='\(xmlEscaped(id))'\(to)>\(EntityCapabilities.discoInfoQuery(node: query.attributes["node"]))</iq>"
        }
        if node.child("ping", namespace: "urn:xmpp:ping") != nil {
            return "<iq type='result' id='\(xmlEscaped(id))'\(to)/>"
        }
        // The app is connected only while in front, so an answer is always "active now".
        if get, sharesLastActivity, !accountFullJID.isEmpty, node.attributes["to"] == accountFullJID,
           let query = node.child("query", namespace: lastActivityNamespace), query.children.isEmpty {
            return "<iq type='result' id='\(xmlEscaped(id))'\(to)><query xmlns='\(lastActivityNamespace)' seconds='0'/></iq>"
        }
        return "<iq type='error' id='\(xmlEscaped(id))'\(to)><error type='cancel'><service-unavailable xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error></iq>"
    }
}

extension XMPPClient {
    /// RFC 6121 §4.3: the contact's server answers with every available resource, as presence.
    public func probePresence(of bare: String) async throws {
        guard phase == .online else { throw XMPPClientError.notConnected }
        try await write(PresenceWire.probeXML(to: bare))
    }
}

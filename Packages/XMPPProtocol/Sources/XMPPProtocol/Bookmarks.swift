import Foundation

/// One XEP-0402 entry: a room on the list this account's devices share.
public struct XMPPBookmark: Sendable, Equatable {
    public let room: String
    /// Whether the account's devices are in the room; false also stands for a removed entry. Nil for an entry that cannot be
    /// followed, because it is malformed or needs a password.
    public let autojoin: Bool?
    public let nickname: String?
    public init(room: String, autojoin: Bool?, nickname: String? = nil) { self.room = room; self.autojoin = autojoin; self.nickname = nickname }
}

enum Bookmarks {
    static let node = "urn:xmpp:bookmarks:1"
    static let owner = "http://jabber.org/protocol/pubsub#owner"
    // A room list past this is cut off, not refused.
    static let maximumRooms = 1_000

    // Only a spelling in normal form can be asked for again by that id.
    static func room(_ id: String?) -> String? {
        guard let id, let jid = JID(id), jid.localpart != nil, jid.resourcepart == nil, jid.bare == id, MessageContent.validAddress(id) else { return nil }
        return id
    }

    static func entry(_ item: XMLNode, namespace container: String) -> XMPPBookmark? {
        guard item.namespace == container, let room = room(item.attributes["id"]) else { return nil }
        if item.name == "retract" { return XMPPBookmark(room: room, autojoin: false) }
        guard item.name == "item" else { return nil }
        guard let conference = try? OMEMOWire.singleton(item, "conference", node) else { return XMPPBookmark(room: room, autojoin: nil) }
        let autojoin = ["true", "1"].contains(conference.attributes["autojoin"]?.trimmingCharacters(in: .whitespacesAndNewlines))
        let nickname = conference.child("nick", namespace: node)?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return XMPPBookmark(room: room, autojoin: autojoin && conference.child("password", namespace: node) != nil ? nil : autojoin,
                            nickname: nickname.flatMap { GroupChatWire.validNickname($0) ? $0 : nil })
    }

    static func fetchXML(_ rooms: [String]) -> String {
        "<pubsub xmlns='\(OMEMOWire.pubsub)'><items node='\(node)'>" + rooms.map { "<item id='\(xmlEscaped($0))'/>" }.joined() + "</items></pubsub>"
    }

    static func entries(fromResult response: XMLNode) throws -> [XMPPBookmark] {
        let items = try OMEMOWire.singleton(OMEMOWire.singleton(response, "pubsub", OMEMOWire.pubsub), "items", OMEMOWire.pubsub)
        guard items.attributes["node"] == node else { throw XMPPIQError.malformedResponse }
        return items.children.compactMap { entry($0, namespace: OMEMOWire.pubsub) }
    }

    // XEP-0402 §5: only a notification from the account's own bare JID counts.
    static func event(_ message: XMLNode, account: String) -> [XMPPBookmark]? {
        guard message.name == "message", message.namespace == "jabber:client", message.attributes["from"] == account,
              let event = try? OMEMOWire.singleton(message, "event", OMEMOWire.eventNamespace),
              let items = try? OMEMOWire.singleton(event, "items", OMEMOWire.eventNamespace), items.attributes["node"] == node else { return nil }
        return items.children.compactMap { entry($0, namespace: OMEMOWire.eventNamespace) }
    }

    // Asserted with every publish and set on a node that has others: only the account itself reads the list.
    static func optionsForm(_ type: String) -> String {
        let options = ["persist_items": "true", "max_items": "max", "send_last_published_item": "never", "access_model": "whitelist"]
        return "<x xmlns='jabber:x:data' type='submit'><field var='FORM_TYPE' type='hidden'><value>http://jabber.org/protocol/pubsub#\(type)</value></field>"
            + options.sorted { $0.key < $1.key }.map { "<field var='pubsub#\($0.key)'><value>\($0.value)</value></field>" }.joined() + "</x>"
    }

    static func publishXML(room: String, nickname: String) -> String {
        "<pubsub xmlns='\(OMEMOWire.pubsub)'><publish node='\(node)'><item id='\(xmlEscaped(room))'>"
            + "<conference xmlns='\(node)' autojoin='true'><nick>\(xmlEscaped(nickname))</nick></conference></item></publish>"
            + "<publish-options>\(optionsForm("publish-options"))</publish-options></pubsub>"
    }

    static var configureXML: String {
        "<pubsub xmlns='\(owner)'><configure node='\(node)'>\(optionsForm("node_config"))</configure></pubsub>"
    }
}

extension XMPPClient {
    // What the account's own devices wrote to its private nodes. Nil for any other message.
    static func ownNodeEvents(_ node: XMLNode, account: String) -> [XMPPEvent]? {
        if let items = DisplayedSync.event(node, accountBareJID: account) { return items.isEmpty ? [] : [.displayedSync(items)] }
        return Bookmarks.event(node, account: account).map { $0.isEmpty ? [] : [.bookmarks($0)] }
    }

    /// The entries that exist for `rooms`, which the caller keeps few: one oversized answer ends the stream. Nil when the
    /// account has no list at all.
    public func bookmarks(for rooms: [String], timeout: Duration = XMPPClient.iqTimeout) async throws -> [XMPPBookmark]? {
        do {
            let reply = try await requestIQ(type: "get", to: groupAccount(), payload: Bookmarks.fetchXML(rooms), timeout: timeout)
            return try Bookmarks.entries(fromResult: reply)
        } catch XMPPIQError.stanza(condition: "item-not-found") { return nil }
    }

    /// The rooms that have an entry, by address alone.
    public func bookmarkedRooms() async throws -> [String] {
        let payload = "<query xmlns='http://jabber.org/protocol/disco#items' node='\(Bookmarks.node)'/>"
        do {
            let reply = try await requestIQ(type: "get", to: groupAccount(), payload: payload)
            let query = try OMEMOWire.singleton(reply, "query", "http://jabber.org/protocol/disco#items")
            return query.children.prefix(Bookmarks.maximumRooms).compactMap { Bookmarks.room($0.attributes["name"]) }
        } catch XMPPIQError.stanza(condition: "item-not-found") { return [] }
    }

    /// False when the list could not be kept to the account itself; nothing is written then.
    public func publishBookmark(room: String, nickname: String) async throws -> Bool {
        guard Bookmarks.room(room) == room, GroupChatWire.validNickname(nickname) else { throw XMPPClientError.invalidConfiguration }
        // Without this feature a server ignores the options, and a new node is open to every contact.
        guard try await discoveryFeatures(for: groupAccount()).contains(PushNotifications.publishOptionsForm) else { return false }
        let payload = Bookmarks.publishXML(room: room, nickname: nickname)
        do { _ = try await requestIQ(type: "set", to: nil, payload: payload) }
        catch XMPPIQError.stanza(condition: "conflict") {
            _ = try await requestIQ(type: "set", to: nil, payload: Bookmarks.configureXML)
            _ = try await requestIQ(type: "set", to: nil, payload: payload)
        }
        return true
    }

    /// Whether an address taken from a list is a room this client can be in. Its features are asked before anything treats it
    /// as a room, and a room that does not answer counts as none.
    public func canJoinGroupRoom(_ room: String) async throws -> Bool {
        guard Bookmarks.room(room) == room else { return false }
        do {
            _ = try GroupChatWire.checkFeatures(try await requestIQ(type: "get", to: room, payload: "<query xmlns='\(GroupChatWire.disco)'/>"), room: room)
            return try await refreshGroupRoom(room).members.contains(groupAccount())
        } catch let error as XMPPIQError where error != .requestLimit { return false
        } catch is XMPPGroupError { return false
        } catch XMPPClientError.timedOut where phase == .online { return false }
    }
}

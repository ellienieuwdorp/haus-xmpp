import Foundation

public enum XMPPGroupError: Error, Sendable, Equatable {
    case unsupportedRoom, incompleteMembership, membershipChanged, notJoined, unknownOccupant, invalidMessage
    /// The room's complete affiliation lists, read and agreed, leave the account out.
    case notMember
}

extension XMPPGroupError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsupportedRoom: "This group's server settings do not support secure group messaging."
        case .incompleteMembership: "The complete group membership could not be verified."
        case .membershipChanged: "Group membership changed. Review the group before retrying."
        case .notJoined: "Reconnect to this group before sending."
        case .unknownOccupant: "This group message's author could not be verified."
        case .invalidMessage: "This encrypted group message could not be validated."
        case .notMember: "This account is not a member of the group."
        }
    }
}

/// The room's own word that it no longer counts us: an XEP-0045 status code on our unavailable self-presence, or the
/// error to our join. Leaving, a disconnect and a server shutdown are not removals.
public enum XMPPGroupRemoval: Sendable, Equatable {
    /// 307: out of the room with the affiliation kept, so a join may succeed.
    case kicked
    /// 301, or `forbidden` to a join.
    case banned
    /// 321, 322, or `registration-required` to a join.
    case notMember
    /// Another of the account's devices left. No presence says so.
    case left
}

/// A complete member/admin/owner union from the authenticated room service. Occupant presence alone is never a
/// membership list: offline members remain recipients.
public struct XMPPGroupRoomSnapshot: Sendable, Equatable, Codable {
    public let room: String
    public let members: [String]
    public let revision: UInt64
    public let joined: Bool
    public init(room: String, members: [String], revision: UInt64, joined: Bool) throws {
        guard OMEMOWire.bareJID(room) == room, !members.isEmpty, members.count <= 100,
              Set(members).count == members.count, members.allSatisfy({ OMEMOWire.bareJID($0) == $0 }) else { throw XMPPGroupError.incompleteMembership }
        self.room = room; self.members = members.sorted(); self.revision = revision; self.joined = joined
    }
    private enum CodingKeys: String, CodingKey { case room, members, revision, joined }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(room: values.decode(String.self, forKey: .room), members: values.decode([String].self, forKey: .members),
                      revision: values.decode(UInt64.self, forKey: .revision), joined: values.decode(Bool.self, forKey: .joined))
    }

}

/// Construct only after validating the room's occupant→real-JID mapping. The nickname is never the cryptographic
/// sender identity.
public enum XMPPGroupProvenance: String, Sendable, Codable { case liveOccupant, ownArchive, roomArchive }

public struct XMPPEncryptedGroupMessage: Sendable, Equatable, Codable {
    public let id: String
    public let room: String
    public let occupant: String
    public let sender: String
    public let envelope: XMPPOMEMOEnvelope
    public let provenance: XMPPGroupProvenance
    public let roomStanzaID: String?
    /// Unencrypted outer `<body/>` fallback: a content hint only.
    public let hasFallbackBody: Bool
    /// A live stanza our server held for this session (see `XMPPEncryptedMessage.serverStamp`). Not encoded.
    public var serverStamp: Date? = nil
    /// False when the sender's address comes from room presence alone, as for a member added since the list was last
    /// read. Only a new read may then let the message decrypt.
    public var senderIsListed = true
    public init(id: String, room: String, occupant: String, sender: String, envelope: XMPPOMEMOEnvelope, provenance: XMPPGroupProvenance = .liveOccupant, roomStanzaID: String? = nil,
                hasFallbackBody: Bool = false) throws {
        guard OMEMOWire.validStanzaID(id), roomStanzaID.map(OMEMOWire.validStanzaID) ?? true, OMEMOWire.bareJID(room) == room,
              occupant.hasPrefix(room + "/"), occupant.utf8.count <= 3071, occupant.count > room.count + 1,
              OMEMOWire.bareJID(sender) == sender, envelope.profile == .modern else { throw XMPPGroupError.invalidMessage }
        self.id = id; self.room = room; self.occupant = occupant; self.sender = sender; self.envelope = envelope; self.provenance = provenance; self.roomStanzaID = roomStanzaID
        self.hasFallbackBody = hasFallbackBody
    }
    private enum CodingKeys: String, CodingKey { case id, room, occupant, sender, envelope, provenance, roomStanzaID, hasFallbackBody, senderIsListed }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: values.decode(String.self, forKey: .id), room: values.decode(String.self, forKey: .room),
                      occupant: values.decode(String.self, forKey: .occupant), sender: values.decode(String.self, forKey: .sender),
                      envelope: values.decode(XMPPOMEMOEnvelope.self, forKey: .envelope),
                      provenance: values.decodeIfPresent(XMPPGroupProvenance.self, forKey: .provenance) ?? .liveOccupant,
                      roomStanzaID: values.decodeIfPresent(String.self, forKey: .roomStanzaID),
                      // Older retained envelopes lack this field.
                      hasFallbackBody: values.decodeIfPresent(Bool.self, forKey: .hasFallbackBody) ?? false)
        senderIsListed = try values.decodeIfPresent(Bool.self, forKey: .senderIsListed) ?? true
    }

}

struct GroupRoomState: Equatable {
    var members: [String] = []
    var occupants: [String: String] = [:]
    var revision: UInt64 = 0
    var joined = false
    var joinFailure: XMPPGroupJoinFailure?
    // The join still waiting for the room's answer.
    var joinAttempt: UUID?
    // The room let us in since `takeAdmittedRooms` was last asked.
    var admitted = false
    var removal: XMPPGroupRemoval?
    var nickname: String?
    var validatedRevision: UInt64? = nil
    // Occupancy a resume restored (`RetainedGroupRoom`): it routes the stanzas the server held for the session, but
    // nothing is sent to the room until a self-ping or our own presence shows the room still counts us.
    var restored = false
    // The room's last discovery advertised `muc#self-ping-optimization`: it answers a self-ping itself.
    var answersSelfPing = false
    // By real address, kept while a member is away so that coming back changes nothing. Empty for restored occupancy.
    var standings: [String: GroupOccupantStanding] = [:]
    var details = XMPPRoomDetails()

    var sendable: Bool { joined && !restored }

    // Membership, occupant addresses and our own occupancy bump `revision`, so an unchanged one means no presence spoke
    // against the validated list.
    private var refreshDecision: GroupRoomRefreshDecision {
        guard !members.isEmpty, let validatedRevision else { return .readTwice }
        return validatedRevision == revision ? .cached : .readOnceExpecting(members)
    }

    // Granting or revoking membership for a user not in the room sends no presence, at most a message (XEP-0045 §9.3,
    // §9.4). Archive paging and the checks between sealing a message and writing it may reuse the validation; sealing and
    // key distribution read at least once so an added member gets the key and a removed one stops getting it.
    func refreshDecision(reusingValidation: Bool) -> GroupRoomRefreshDecision {
        let decision = refreshDecision
        guard !reusingValidation, decision == .cached else { return decision }
        return .readOnceExpecting(members)
    }

    mutating func markValidated(_ members: [String]) {
        self.members = members
        validatedRevision = revision
    }

    mutating func requestNickname(_ nickname: String) {
        joinFailure = nil
        removal = nil
        // A join over restored occupancy waits for the room's own answer like any other.
        if restored { restored = false; joined = false; revision &+= 1 }
        guard self.nickname != nickname else { return }
        self.nickname = nickname
        joined = false
        revision &+= 1
    }
}

enum GroupChatWire {
    static func validNickname(_ nickname: String) -> Bool {
        !nickname.isEmpty && nickname.utf8.count <= 128 && !nickname.contains("/")
            && !nickname.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f })
    }
    static let muc = "http://jabber.org/protocol/muc"
    static let user = muc + "#user"
    static let admin = muc + "#admin"
    static let disco = "http://jabber.org/protocol/disco#info"
    static let selfPingOptimization = muc + "#self-ping-optimization"
    @discardableResult
    static func checkFeatures(_ reply: XMLNode, room: String) throws -> Bool {
        guard reply.attributes["from"] == room else { throw XMPPGroupError.unsupportedRoom }
        let query = try OMEMOWire.singleton(reply, "query", disco)
        let features = Set(query.children.filter { $0.name == "feature" && $0.namespace == disco }.compactMap { $0.attributes["var"] })
        guard features.contains("muc_nonanonymous"), features.contains("muc_membersonly"), features.contains("urn:xmpp:sid:0"),
              !features.contains("muc_semianonymous"), !features.contains("muc_open") else { throw XMPPGroupError.unsupportedRoom }
        return features.contains(selfPingOptimization)
    }
    static func members(_ reply: XMLNode, room: String, affiliation: String) throws -> [String] {
        guard reply.attributes["from"] == room else { throw XMPPGroupError.incompleteMembership }
        let query = try OMEMOWire.singleton(reply, "query", admin)
        guard query.children.count <= 100 else { throw XMPPGroupError.incompleteMembership }
        return try query.children.map { item in
            guard item.name == "item", item.namespace == admin, item.attributes["affiliation"] == affiliation,
                  let jid = item.attributes["jid"], !jid.contains("/"), let bare = OMEMOWire.bareJID(jid) else { throw XMPPGroupError.incompleteMembership }
            return bare
        }
    }
    static func message(_ node: XMLNode, account: String, room: String, state: GroupRoomState) throws -> XMPPEncryptedGroupMessage {
        guard node.name == "message", node.namespace == "jabber:client", node.attributes["type"] == "groupchat",
              let occupant = node.attributes["from"], OMEMOWire.bareJID(occupant) == room,
              let sender = state.occupants[occupant], state.joined,
              node.attributes["to"].map({ OMEMOWire.bareJID($0) == account }) ?? true,
              node.children.filter({ $0.name == "encrypted" }).count == 1,
              let encrypted = node.children.first(where: { $0.name == "encrypted" }) else { throw XMPPGroupError.unknownOccupant }
        let xs = node.children.filter { $0.name == "x" && $0.namespace == user }
        guard xs.count <= 1 else { throw XMPPGroupError.unknownOccupant }
        if let x = xs.first {
            let items = x.children.filter { $0.name == "item" && $0.namespace == user }
            guard items.count <= 1 else { throw XMPPGroupError.unknownOccupant }
            if let jid = items.first?.attributes["jid"] {
                guard OMEMOWire.bareJID(jid) == sender else { throw XMPPGroupError.unknownOccupant }
            }
        }
        var message = try XMPPEncryptedGroupMessage(id: node.attributes["id"] ?? UUID().uuidString, room: room, occupant: occupant,
                                                    sender: sender, envelope: OMEMOWire.parseEnvelope(encrypted), roomStanzaID: stanzaID(node, room: room),
                                                    hasFallbackBody: !node.children("body", namespace: "jabber:client").isEmpty)
        message.senderIsListed = state.members.contains(sender)
        return message
    }
    // XEP-0425: only the room itself, never an occupant, may remove someone else's message.
    static func moderation(_ node: XMLNode, room: String) -> XMPPRetraction? {
        let retractions = node.children("retract", namespace: "urn:xmpp:message-retract:1")
        guard node.attributes["type"] == "groupchat", node.attributes["from"].flatMap(JID.normalized) == room,
              retractions.count == 1, retractions[0].children("moderated", namespace: "urn:xmpp:message-moderate:1").count == 1,
              let target = retractions[0].attributes["id"], OMEMOWire.validStanzaID(target) else { return nil }
        // One removal per message, live or archived, under an ID no stanza can carry and so no one else can take.
        return XMPPRetraction(id: "moderated " + target, from: room, to: nil, targetID: target, isModeration: true)
    }
    // Only inside an authenticated MAM query. Historical nicknames cannot use today's occupant map: the service must
    // include the archived author's real JID.
    static func archivedMessage(_ node: XMLNode, account: String, archiveRoom: String?, knownRooms: Set<String>, archiveID: String? = nil) throws -> XMPPEncryptedGroupMessage {
        guard node.attributes["type"] == "groupchat", let from = node.attributes["from"],
              let fromBare = OMEMOWire.bareJID(from), node.children.filter({ $0.name == "encrypted" }).count == 1,
              let encrypted = node.children.first(where: { $0.name == "encrypted" }) else { throw XMPPGroupError.invalidMessage }
        let room: String, sender: String, occupant: String
        if archiveRoom == nil, fromBare == account, let to = node.attributes["to"], OMEMOWire.bareJID(to) == to, to != account {
            room = to; sender = account; occupant = room + "/archived-own-device"
        } else {
            room = fromBare; occupant = from
            guard room != account, archiveRoom.map({ $0 == room && knownRooms.contains(room) }) ?? true, from.hasPrefix(room + "/"),
                  node.attributes["to"].map({ OMEMOWire.bareJID($0) == account }) ?? true else { throw XMPPGroupError.invalidMessage }
            let xs = node.children.filter { $0.name == "x" && $0.namespace == user }
            guard xs.count == 1 else { throw XMPPGroupError.unknownOccupant }
            let items = xs[0].children.filter { $0.name == "item" && $0.namespace == user }
            guard items.count == 1, let jid = items[0].attributes["jid"].flatMap(OMEMOWire.bareJID) else { throw XMPPGroupError.unknownOccupant }
            sender = jid
        }
        return try .init(id: node.attributes["id"] ?? UUID().uuidString, room: room, occupant: occupant, sender: sender,
                         envelope: OMEMOWire.parseEnvelope(encrypted), provenance: archiveRoom == nil ? .ownArchive : .roomArchive,
                         roomStanzaID: stanzaID(node, room: room, archiveID: archiveRoom == nil ? nil : archiveID),
                         hasFallbackBody: !node.children("body", namespace: "jabber:client").isEmpty)
    }
    static func stanzaID(_ node: XMLNode, room: String, archiveID: String? = nil) throws -> String? {
        let identifiers = node.children.filter { $0.name == "stanza-id" && $0.namespace == "urn:xmpp:sid:0" && $0.attributes["by"].flatMap(JID.normalized) == room }
        guard identifiers.count <= 1 else { throw XMPPGroupError.invalidMessage }
        let value = identifiers.first?.attributes["id"]
        if let identifier = identifiers.first {
            guard let value, OMEMOWire.validStanzaID(value), identifier.children.isEmpty, identifier.text.isEmpty else { throw XMPPGroupError.invalidMessage }
        }
        if let archiveID {
            guard OMEMOWire.validStanzaID(archiveID), value.map({ $0 == archiveID }) ?? true else { throw XMPPGroupError.invalidMessage }
        }
        // XEP-0444 requires the room-assigned stanza-id; a MAM cursor alone does not make a message a reaction target.
        return value
    }
    static func applyPresence(_ node: XMLNode, room: String, account: String, state: inout GroupRoomState) {
        guard let occupant = node.attributes["from"], node.attributes["to"].map({ OMEMOWire.bareJID($0) == account }) ?? true else { return }
        // XEP-0045 rooms may refuse a join from their bare address.
        if occupant == room, node.attributes["type"] == "error", state.joinAttempt != nil {
            return refuse(node, room: room, account: account, state: &state)
        }
        guard occupant.hasPrefix(room + "/") else { return }
        var changed = false
        let occupancy = (state.joined, state.restored)
        defer { if changed || (state.joined, state.restored) != occupancy { state.revision &+= 1 } }
        // While a nickname change waits for its answer, another member may be the one holding the nickname.
        let ownOccupant = occupant == room + "/" + (state.nickname ?? "") && (state.occupants[occupant] ?? account) == account
        let xs = node.children.filter { $0.name == "x" && $0.namespace == user }
        let items = xs.first?.children.filter { $0.name == "item" && $0.namespace == user } ?? []
        // Nonanonymous rooms can expose one item per session of the same occupant; all must name one real identity and
        // affiliation.
        guard node.attributes["type"] == nil, xs.count == 1, !items.isEmpty, items.count <= 100,
              let jid = items[0].attributes["jid"].flatMap(OMEMOWire.bareJID),
              let affiliation = items[0].attributes["affiliation"], ["member", "admin", "owner"].contains(affiliation),
              items.allSatisfy({ $0.attributes["jid"].flatMap(OMEMOWire.bareJID) == jid && $0.attributes["affiliation"] == affiliation }) else {
            if node.attributes["type"] == "error" {
                // Only our own join is answered with an error, even when the address it names is another member's.
                if occupant == room + "/" + (state.nickname ?? "") { refuse(node, room: room, account: account, state: &state) }
                return
            }
            let gone = state.occupants[occupant]
            changed = ownOccupant || !staysMember(node, items: items, standing: gone.flatMap { state.standings[$0] })
            if changed, let gone { state.standings[gone] = nil }
            state.occupants[occupant] = nil
            if ownOccupant {
                state.joined = false; state.restored = false
                state.removal = removal(node)
            }
            return
        }
        // A complete membership refresh is still required before this mapping can authorize message routing.
        let standing = GroupOccupantStanding(affiliation: affiliation, role: items[0].attributes["role"])
        changed = state.standings[jid] != standing || state.occupants[occupant].map { $0 != jid } ?? false
        state.occupants[occupant] = jid
        state.standings[jid] = standing
        let admitsUs = jid == account && xs[0].children.contains {
            $0.name == "status" && $0.namespace == user && $0.attributes["code"] == "110"
        }
        guard ownOccupant || (admitsUs && state.nickname != nil) else { return }
        // Status 110 names our occupant even when the room assigned (210) or normalised the nickname.
        let nickname = String(occupant.dropFirst(room.count + 1))
        // The answer to a rejoin counts too: a room that had dropped us unnoticed sent nothing meanwhile.
        let entered = !state.joined || state.joinAttempt != nil
        state.joined = admitsUs && validNickname(nickname)
        state.restored = false
        guard state.joined else { return }
        state.nickname = nickname
        state.removal = nil
        state.joinFailure = nil
        state.joinAttempt = nil
        if entered { state.admitted = true }
    }
    static func isFromRoom(_ node: XMLNode) -> Bool { node.attributes["type"] == "groupchat" || isAffiliationNotice(node) }
    // XEP-0045 §9.4: how a room tells of a member who is not in it. Only the room itself writes from its bare address.
    static func isAffiliationNotice(_ node: XMLNode) -> Bool {
        guard node.attributes["type"] ?? "normal" == "normal", let from = node.attributes["from"], OMEMOWire.bareJID(from) == from,
              !OMEMOWire.hasEncryptedContent(node) else { return false }
        return node.children("x", namespace: user).contains { x in
            x.children("item", namespace: user).contains { $0.attributes["affiliation"] != nil && $0.attributes["jid"] != nil }
        }
    }
    // Going offline or leaving keeps the affiliation, and an absent member is still a recipient.
    private static func staysMember(_ node: XMLNode, items: [XMLNode], standing: GroupOccupantStanding?) -> Bool {
        guard node.attributes["type"] == "unavailable", removal(node) == nil,
              let affiliation = items.first?.attributes["affiliation"], ["member", "admin", "owner"].contains(affiliation),
              items.allSatisfy({ $0.attributes["affiliation"] == affiliation }) else { return false }
        return standing.map { $0.affiliation == affiliation } ?? true
    }
    private static func refuse(_ node: XMLNode, room: String, account: String, state: inout GroupRoomState) {
        if let own = state.nickname.map({ room + "/" + $0 }), state.occupants[own] == account { state.occupants[own] = nil }
        state.joined = false; state.restored = false
        state.joinFailure = .refused(condition: errorCondition(node))
        state.removal = removal(node)
    }
    // A nickname change (303) and a shutdown (332) come with unavailable self-presence too and are not removals.
    static func removal(_ node: XMLNode) -> XMPPGroupRemoval? {
        guard node.attributes["type"] != "error" else {
            return switch errorCondition(node) {
            case "forbidden": .banned
            case "registration-required": .notMember
            default: nil
            }
        }
        let xs = node.children.filter { $0.name == "x" && $0.namespace == user }
        guard node.attributes["type"] == "unavailable", xs.count == 1 else { return nil }
        let codes = Set(xs[0].children.filter { $0.name == "status" && $0.namespace == user }.compactMap { $0.attributes["code"] })
        guard !codes.contains("303") else { return nil }
        if codes.contains("301") { return .banned }
        if codes.contains("321") || codes.contains("322") { return .notMember }
        return codes.contains("307") ? .kicked : nil
    }
    // One defined condition; `undefined-condition` for anything else.
    static func errorCondition(_ node: XMLNode) -> String {
        let errors = node.children("error", namespace: "jabber:client")
        let named = errors.count == 1 ? errors[0].children.first { $0.namespace == XMPPMessageError.stanzasNamespace && $0.name != "text" }?.name : nil
        return named.flatMap { XMPPMessageError.conditions.contains($0) ? $0 : nil } ?? "undefined-condition"
    }
    static func outgoing(room: String, envelope: XMPPOMEMOEnvelope, id: String) throws -> String {
        guard envelope.profile == .modern, envelope.payload != nil, OMEMOWire.bareJID(room) == room else { throw XMPPGroupError.invalidMessage }
        return try OMEMOWire.messageXML(to: room, envelope: envelope, id: id).replacingOccurrences(of: "type='chat'", with: "type='groupchat'")
    }
}

extension XMPPClient {
    /// Why the room last removed us or refused our join; a later join clears this.
    public func groupRoomRemoval(_ room: String) -> XMPPGroupRemoval? { groupRooms[room]?.removal }
    public func groupRoomSnapshot(_ room: String) throws -> XMPPGroupRoomSnapshot? {
        guard let state = groupRooms[room], !state.members.isEmpty else { return nil }
        return try .init(room: room, members: state.members, revision: state.revision, joined: state.sendable)
    }
    func validateGroupWrite(_ snapshot: XMPPGroupRoomSnapshot?) throws {
        guard let snapshot else { return }
        guard let current = groupRooms[snapshot.room], current.sendable,
              current.revision == snapshot.revision, current.members == snapshot.members else { throw XMPPGroupError.membershipChanged }
    }

    /// The server offers no transactional membership revision. The first validation on a stream needs two matching
    /// full reads with no presence change between; later refreshes accept one read equal to the last validated list (a
    /// change and its reversal between reads is invisible to two reads as well). A resume that restored the room's
    /// occupancy continues the stream it was validated on. Callers still revalidate before a send
    /// (`validateGroupWrite` compares the revision at write time).
    public func refreshGroupRoom(_ room: String) async throws -> XMPPGroupRoomSnapshot {
        try await refreshGroupRoom(room, reusingValidation: false)
    }

    /// `reusingValidation: true` returns the last validated list without a read while no presence changed the room's
    /// membership. Only for archive paging after the walk validated the room, and between sealing a message and writing
    /// it: affiliation changes for absent users send no presence, so this may be stale until the next read.
    public func refreshGroupRoom(_ room: String, reusingValidation: Bool) async throws -> XMPPGroupRoomSnapshot {
        let account = try groupAccount()
        guard OMEMOWire.bareJID(room) == room else { throw XMPPGroupError.unsupportedRoom }
        if groupRooms[room] == nil { groupRooms[room] = GroupRoomState() }
        let key: GroupRoomRefreshKey
        let refresh: GroupRoomRefresh
        if let joined = GroupRoomRefreshKey.joinable(room: room, reusingValidation: reusingValidation).first(where: { roomRefreshes[$0] != nil }),
           var shared = roomRefreshes[joined] {
            shared.waiters += 1
            roomRefreshes[joined] = shared
            key = joined
            refresh = shared
        } else {
            let id = UUID()
            key = GroupRoomRefreshKey(room: room, reusesValidation: reusingValidation)
            refresh = GroupRoomRefresh(id: id, task: Task { try await self.validateGroupRoom(room, account: account, key: key, refresh: id) }, waiters: 1)
            roomRefreshes[key] = refresh
        }
        return try await withTaskCancellationHandler {
            try await refresh.task.value
        } onCancel: {
            Task { await self.leaveGroupRoomRefresh(key, id: refresh.id) }
        }
    }
    private func leaveGroupRoomRefresh(_ key: GroupRoomRefreshKey, id: UUID) {
        guard var refresh = roomRefreshes[key], refresh.id == id else { return }
        refresh.waiters -= 1
        if refresh.waiters > 0 { roomRefreshes[key] = refresh; return }
        roomRefreshes[key] = nil
        refresh.task.cancel()
    }
    private func validateGroupRoom(_ room: String, account: String, key: GroupRoomRefreshKey, refresh id: UUID) async throws -> XMPPGroupRoomSnapshot {
        defer { if roomRefreshes[key]?.id == id { roomRefreshes[key] = nil } }
        for _ in 0..<3 {
            try Task.checkCancellation()
            guard let current = groupRooms[room] else { throw XMPPGroupError.notJoined }
            let revision = current.revision
            let members: [String]
            switch current.refreshDecision(reusingValidation: key.reusesValidation) {
            case .cached:
                return try XMPPGroupRoomSnapshot(room: room, members: current.members, revision: revision, joined: current.sendable)
            case .readOnceExpecting(let previous):
                let first = try await readGroupMembers(room)
                guard revision == groupRooms[room]?.revision else { continue }
                if first == previous { members = first; break }
                let second = try await readGroupMembers(room)
                guard first == second, revision == groupRooms[room]?.revision else { continue }
                members = first
            case .readTwice:
                let first = try await readGroupMembers(room)
                let second = try await readGroupMembers(room)
                guard first == second, revision == groupRooms[room]?.revision else { continue }
                members = first
            }
            guard members.contains(account) else { throw XMPPGroupError.notMember }
            guard try groupAccount() == account, var state = groupRooms[room] else { throw XMPPGroupError.notJoined }
            state.markValidated(members)
            knownRooms.insert(room)
            state.occupants = state.occupants.filter { members.contains($0.value) }
            groupRooms[room] = state
            return try XMPPGroupRoomSnapshot(room: room, members: members, revision: revision, joined: state.sendable)
        }
        throw XMPPGroupError.membershipChanged
    }
    // One read is the four queries in flight together: serial queries would be no more atomic, and the
    // caller's revision checks around the read are what detect a change. The features are checked before any list is
    // used.
    private func readGroupMembers(_ room: String) async throws -> [String] {
        func affiliationQuery(_ affiliation: String) -> String {
            "<query xmlns='\(GroupChatWire.admin)'><item affiliation='\(affiliation)'/></query>"
        }
        async let disco = requestIQ(type: "get", to: room, payload: "<query xmlns='\(GroupChatWire.disco)'/>")
        async let members = requestIQ(type: "get", to: room, payload: affiliationQuery("member"))
        async let admins = requestIQ(type: "get", to: room, payload: affiliationQuery("admin"))
        async let owners = requestIQ(type: "get", to: room, payload: affiliationQuery("owner"))
        let about = try await disco
        groupRooms[room]?.answersSelfPing = try GroupChatWire.checkFeatures(about, room: room)
        try noteRoomDetails(room, name: XMPPRoomDetails.name(about))
        var all = try GroupChatWire.members(try await members, room: room, affiliation: "member")
        all += try GroupChatWire.members(try await admins, room: room, affiliation: "admin")
        all += try GroupChatWire.members(try await owners, room: room, affiliation: "owner")
        guard !all.isEmpty, all.count <= 100, Set(all).count == all.count else { throw XMPPGroupError.incompleteMembership }
        return all.sorted()
    }
    /// `saved` names us in a room a resumed stream may still be in without this client knowing.
    public func leaveGroupRoom(_ room: String, nickname saved: String? = nil) async throws {
        guard let nickname = groupRooms[room]?.nickname ?? saved else { return }
        groupRooms[room] = nil
        try await groupWrite("<presence to='\(xmlEscaped(room + "/" + nickname))' type='unavailable'/>")
    }
}

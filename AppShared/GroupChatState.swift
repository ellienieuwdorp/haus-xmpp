import Foundation
import OMEMO
import XMPPProtocol

struct GroupChatState {
    var members: [String] = []
    // The room's, unencrypted.
    var subject: String?
    var devices: [EncryptionDevice] = []
    var devicesLoaded = false
    var localDeviceID: UInt32?
    var localFingerprint: String?
    // A transport fact: it gates sending and never the trust pill. Being admitted ends a removal.
    var joined = false {
        didSet { if joined { removal = nil; mayRejoin = false; joinFailure = nil; rejoining = false } }
    }
    var issue: String?
    // Members, by address, that sending waits for.
    private(set) var withoutKeys: [String] = []
    // The room's own word that it no longer counts us, held across disconnects until a join succeeds.
    private(set) var removal: XMPPGroupRemoval?
    // A kick and leaving keep the affiliation; otherwise only a membership read that lists us again makes a join worth trying.
    private(set) var mayRejoin = false

    private(set) var joinFailure: String?
    // The membership the last presence event showed, on its connection.
    private var seenMembership: (connection: UUID, revision: UInt64)?
    private(set) var rejoining = false
    var canRejoin: Bool { !rejoining && (mayRejoin || joinFailure != nil) }

    init(members: [String] = [], devices: [EncryptionDevice]? = nil) {
        self.members = members
        self.devices = devices ?? []
        devicesLoaded = devices != nil
    }

    // True when who is in the group changed, our own place included, since the last call, or a failure may be over.
    mutating func noteMembership(_ snapshot: XMPPGroupRoomSnapshot?, connection: UUID) -> Bool {
        joined = snapshot?.joined == true
        guard let snapshot else { seenMembership = nil; return false }
        let failed = issue != nil
        members = snapshot.members
        issue = nil
        defer { seenMembership = (connection, snapshot.revision) }
        return failed || seenMembership.map { $0 != (connection, snapshot.revision) } ?? true
    }

    mutating func noteRemoval(_ removal: XMPPGroupRemoval) {
        joined = false
        rejoining = false
        joinFailure = nil
        guard self.removal != removal else { return }
        self.removal = removal
        // After leaving, the room counts from the start again, so the next join can end on the number seen last.
        seenMembership = nil
        mayRejoin = removal == .kicked || removal == .left
    }

    mutating func noteRejoining() { rejoining = true }

    // A connection that ended under the join says nothing about the room.
    mutating func noteJoinFailure(_ error: any Error) {
        rejoining = false
        if error is CancellationError || error is XMPPClientError { return }
        if case .notMember? = error as? XMPPGroupError { return noteRemoval(.notMember) }
        joined = false
        joinFailure = switch error {
        case XMPPGroupJoinFailure.unanswered: "The group isn’t answering."
        case XMPPGroupJoinFailure.refused(let condition), XMPPIQError.stanza(let condition): Self.refusal(condition)
        default: Self.failure(error)
        }
    }

    // A membership read that leaves us out is the room's answer, as a removal presence is.
    mutating func noteFailure(_ error: any Error, issue: String? = nil) {
        if let issue { self.issue = issue }
        switch error as? OMEMOError {
        case .membersWithoutKeys(let members)?: withoutKeys = members
        // Devices are reviewed once every member has keys.
        case .trustRequired?: withoutKeys = []
        default: break
        }
        if case .notMember? = error as? XMPPGroupError { noteRemoval(.notMember) }
    }

    mutating func notePrepared() {
        issue = nil
        withoutKeys = []
    }

    mutating func noteMembershipConfirmed() {
        notePrepared()
        if removal != nil { mayRejoin = true }
    }

    static func failure(_ error: any Error) -> String {
        switch error as? XMPPGroupError {
        case .unsupportedRoom: "This group must be members-only and share its members’ addresses."
        case .incompleteMembership: "The group could not confirm its complete member list or your membership."
        case .membershipChanged: "Group membership changed. Refresh the group and try again."
        case .notJoined: "This account has not joined the group yet."
        case .notMember: "You’re not a member of this group."
        default: (error as? OMEMOError)?.errorDescription ?? "Could not open this group. Check its address and your membership."
        }
    }

    private static func refusal(_ condition: String) -> String {
        switch condition {
        case "conflict": "Another member uses your nickname."
        case "item-not-found", "gone", "not-allowed": "This group no longer exists."
        case "not-authorized": "This group needs a password."
        case "not-acceptable": "This group only accepts a registered nickname."
        case "service-unavailable": "The group is full or not available."
        case "remote-server-not-found", "remote-server-timeout": "The group isn’t answering."
        default: "The group could not let you in."
        }
    }

    // A device rejected on the account itself is left out of group sends (`groupRecipients`) instead of holding them.
    func needsReview(account: String) -> Bool {
        devices.contains { $0.active && !$0.trust.permitsEncryption && !$0.isLeftOutOfGroups(account: account) }
    }
    func status(account: String) -> String {
        if removal != nil, joinFailure == nil { return removal == .left ? "You left this group on another device" : "You’re not a member of this group" }
        if let issue = joinFailure ?? issue { return issue }
        if !joined { return "Waiting to join group" }
        if needsReview(account: account) { return "Review group encryption devices" }
        if !withoutKeys.isEmpty { return "Waiting for encryption keys" }
        return "Group messages are end-to-end encrypted"
    }
}

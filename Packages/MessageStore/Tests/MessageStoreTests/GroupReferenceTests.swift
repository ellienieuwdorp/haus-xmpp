import Foundation
import Testing
@testable import MessageStore

private func withGroupStore(_ operation: (MessageStore) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let store = try MessageStore(url: directory.appendingPathComponent("groups.sqlite"))
    do {
        try await store.acquireTransportOwnership()
        try await operation(store)
        try await store.close()
        try FileManager.default.removeItem(at: directory)
    } catch {
        try await store.close()
        try FileManager.default.removeItem(at: directory)
        throw error
    }
}
@Test func groupSealDoesNotMisrepresentOriginAsRoomAssignedReference() async throws {
    try await withGroupStore { store in
        try await store.upsertChat(accountID: "self", chatID: "room", title: "Room")
        _ = try await store.enqueueOutgoing(.init(id: "own", accountID: "self", chatID: "room", senderID: "self", body: "Group", isOutgoing: true))
        try await store.saveEncryptionState(accountID: "self", expectedRevision: nil, data: Data([1]))
        try await store.sealQueuedOutgoing(accountID: "self", messageID: "own", profile: "modern", expectedRevision: 1, state: Data([2]), wire: Data([3]), authenticateWireID: false)
        #expect(try await store.reactionReference(accountID: "self", messageID: "own") == nil)
        #expect(try await store.message(accountID: "self", messageID: "own")?.wireIDAuthenticated == false)
        #expect(try await !store.reconcileArchivedOutgoing(accountID: "self", messageID: "own", expectedEncryptedWire: Data([0]), groupRoom: "room", roomStanzaID: "room-id"))
        #expect(try await store.reactionReference(accountID: "self", messageID: "own") == nil)
        #expect(try await store.reconcileArchivedOutgoing(accountID: "self", messageID: "own", expectedEncryptedWire: Data([3]), groupRoom: "room", roomStanzaID: "room-id"))
        #expect(try await store.reactionReference(accountID: "self", messageID: "own") == "room-id")
        await #expect(throws: MessageStoreError.conflictingIdentity) {
            try await store.reconcileArchivedOutgoing(accountID: "self", messageID: "own", expectedEncryptedWire: Data([3]), groupRoom: "room", roomStanzaID: "changed")
        }
    }
}
@Test func groupReferenceAndReactionCommitTogetherWithoutFakeMessagesAndCollisionsSuppressProjection() async throws {
    try await withGroupStore { store in
        try await store.saveEncryptionState(accountID: "self", expectedRevision: nil, data: Data([1]))
        let target = StoredMessage(id: "target", accountID: "self", chatID: "room", senderID: "alice", body: "Target", encryptionProfile: "modern")
        try await store.commitEncryptedIncoming(accountID: "self", sender: "alice", digest: "cipher", expectedRevision: 1, state: Data([2]), message: target, groupRoom: "room", roomStanzaID: "room-id")
        let reaction = AuthenticatedReaction(id: "reaction", chatID: "room", actorID: "bob", targetWireID: "room-id", reactions: ["👍"], updatedAt: Date())
        await #expect(throws: MessageStoreError.invalidValue) {
            try await store.commitEncryptedIncoming(accountID: "self", sender: "bob", digest: "rx", expectedRevision: 2, state: Data([3]), message: nil, reaction: reaction)
        }
        #expect(try await store.encryptionState(accountID: "self")?.revision == 2)
        try await store.commitEncryptedIncoming(accountID: "self", sender: "bob", digest: "rx", expectedRevision: 2, state: Data([3]), message: nil, reaction: reaction, groupRoom: "room")
        #expect(try await store.messages(accountID: "self", chatID: "room").count == 1)
        #expect(try await store.eventsForChat(accountID: "self", chatID: "room", messageIDs: ["target"])["target"]?.compactMap(AuthenticatedReaction.init).first?.actorID == "bob")
        #expect(try await store.reactionTarget(accountID: "self", chatID: "another-room", wireID: "room-id") == nil)
        let collision = StoredMessage(id: "collision", accountID: "self", chatID: "room", senderID: "carol", body: "Different", encryptionProfile: "modern")
        try await store.commitEncryptedIncoming(accountID: "self", sender: "carol", digest: "cipher2", expectedRevision: 3, state: Data([4]), message: collision, groupRoom: "room", roomStanzaID: "room-id")
        #expect(try await store.reactionTarget(accountID: "self", chatID: "room", wireID: "room-id") == nil)
        #expect(try await store.eventsForChat(accountID: "self", chatID: "room", messageIDs: ["target"]).isEmpty)
    }
}

private enum RoomEntry { case message(StoredMessage, stanzaID: String), event(MessageEvent) }

private func permutations<T>(_ values: [T]) -> [[T]] {
    guard values.count > 1 else { return [values] }
    return values.indices.flatMap { index in
        var rest = values
        let first = rest.remove(at: index)
        return permutations(rest).map { [first] + $0 }
    }
}

@Test func roomEditsAndRetractionsReachOnlyTheirSendersMessageInAnyOrder() async throws {
    try await withGroupStore { store in
        try await store.saveEncryptionState(accountID: "self", expectedRevision: nil, data: Data([1]))
        for (run, order) in permutations(Array(0..<5)).enumerated() {
            let room = "room-\(run)"
            func message(_ sender: String, _ body: String) -> RoomEntry {
                .message(StoredMessage(id: "\(sender)-\(run)", accountID: "self", chatID: room, senderID: sender, body: body,
                                       sentAt: Date(timeIntervalSince1970: 100), encryptionProfile: "modern",
                                       wireID: MessageEvent.roomReference(sender: sender, id: "same-id")), stanzaID: "stanza-\(sender)")
            }
            func edit(_ id: String, _ sender: String, names target: String, _ body: String, at: TimeInterval) throws -> RoomEntry {
                .event(MessageEvent(id: "\(id)-\(run)", chatID: room, actorID: sender,
                                    targetWireID: try #require(MessageEvent.roomReference(sender: sender, id: target)), kind: .correction,
                                    payload: try MessageEvent.correctionPayload(body), updatedAt: Date(timeIntervalSince1970: at)))
            }
            let entries = [message("alice@x", "First"), try edit("e1", "alice@x", names: "same-id", "Second", at: 110),
                           // XEP-0308 clients may name the previous edit instead of the original.
                           try edit("e2", "alice@x", names: "e1-\(run)", "Third", at: 120),
                           try edit("m1", "mallory@x", names: "e1-\(run)", "Hijacked", at: 130),
                           .event(MessageEvent(id: "m2-\(run)", chatID: room, actorID: "mallory@x", targetWireID: "stanza-alice@x", kind: .retraction,
                                               payload: "{}", updatedAt: Date(timeIntervalSince1970: 140))),
                           message("mallory@x", "Other")]
            for index in order + [5] {
                let revision = try #require(try await store.encryptionStateRevision(accountID: "self"))
                let state = Data([UInt8(revision % 250)]), digest = "\(run)-\(index)"
                switch entries[index] {
                case .message(let message, let stanzaID):
                    try await store.commitEncryptedIncoming(accountID: "self", sender: message.senderID, digest: digest, expectedRevision: revision,
                                                            state: state, message: message, groupRoom: room, roomStanzaID: stanzaID)
                case .event(let event):
                    try await store.commitEncryptedIncoming(accountID: "self", sender: event.actorID, digest: digest, expectedRevision: revision,
                                                            state: state, message: nil, event: event, groupRoom: room)
                }
            }
        }
        for chat in try await store.chats(accountID: "self") {
            let ids = try await store.messages(accountID: "self", chatID: chat.id).map(\.id)
            let events = try await store.eventsForChat(accountID: "self", chatID: chat.id, messageIDs: Set(ids))
            let shown = try await store.messages(accountID: "self", chatID: chat.id).map { $0.applying(events[$0.id] ?? []) }
            #expect(shown.map(\.body) == ["Third", "Other"] && shown.allSatisfy { !$0.isRetracted }, "\(chat.id)")
            #expect(chat.unreadCount == 2)
        }
    }
}

@Test func aRoomRetractionShowsInTheChatListAndWithdrawsTheAlert() async throws {
    try await withGroupStore { store in
        try await store.saveEncryptionState(accountID: "self", expectedRevision: nil, data: Data([1]))
        let target = StoredMessage(id: "target", accountID: "self", chatID: "room", senderID: "alice@x", body: "Oops", encryptionProfile: "modern",
                                   wireID: MessageEvent.roomReference(sender: "alice@x", id: "origin"))
        try await store.commitEncryptedIncoming(accountID: "self", sender: "alice@x", digest: "1", expectedRevision: 1, state: Data([2]), message: target,
                                                groupRoom: "room", roomStanzaID: "stanza", groupMembers: ["alice@x", "self"])
        #expect(try await store.pendingNotificationMessageIDs(accountID: "self") == ["target"])
        let edit = MessageEvent(id: "edit", chatID: "room", actorID: "alice@x", targetWireID: try #require(target.wireID), kind: .correction,
                                payload: try MessageEvent.correctionPayload("Fixed"), updatedAt: Date(timeIntervalSince1970: 1))
        try await store.commitEncryptedIncoming(accountID: "self", sender: "alice@x", digest: "2", expectedRevision: 2, state: Data([3]), message: nil,
                                                event: edit, groupRoom: "room")
        #expect(try await store.chats(accountID: "self").first?.lastMessage?.body == "Fixed")
        #expect(try await store.pendingNotificationMessageIDs(accountID: "self") == ["target"])
        let retraction = MessageEvent(id: "unsend", chatID: "room", actorID: "alice@x", targetWireID: "stanza", kind: .retraction, payload: "{}",
                                      updatedAt: Date(timeIntervalSince1970: 2))
        try await store.commitEncryptedIncoming(accountID: "self", sender: "alice@x", digest: "3", expectedRevision: 3, state: Data([4]), message: nil,
                                                event: retraction, groupRoom: "room")
        #expect(try await store.chats(accountID: "self").first?.lastMessage?.isRetracted == true)
        #expect(try await store.pendingNotificationMessageIDs(accountID: "self").isEmpty)
    }
}

@Test func aModeratorsRemovalIsTheRoomsAloneAndNeverTheSendersUnsend() async throws {
    try await withGroupStore { store in
        try await store.saveEncryptionState(accountID: "self", expectedRevision: nil, data: Data([1]))
        func removal(by actor: String) -> MessageEvent {
            MessageEvent(id: "stanza", chatID: "room", actorID: actor, targetWireID: "stanza", kind: .retraction, payload: MessageEvent.moderation,
                         updatedAt: Date(timeIntervalSince1970: 1))
        }
        await #expect(throws: MessageStoreError.invalidValue) {
            try await store.recordEvent(accountID: "self", event: removal(by: "mallory@x"), groupRoom: "room")
        }
        await #expect(throws: MessageStoreError.invalidValue) { try await store.recordEvent(accountID: "self", event: removal(by: "room")) }
        // The archive can return the removal before the message.
        try await store.recordEvent(accountID: "self", event: removal(by: "room"), groupRoom: "room")
        let target = StoredMessage(id: "target", accountID: "self", chatID: "room", senderID: "alice@x", body: "Spam", encryptionProfile: "modern",
                                   wireID: MessageEvent.roomReference(sender: "alice@x", id: "origin"))
        try await store.commitEncryptedIncoming(accountID: "self", sender: "alice@x", digest: "1", expectedRevision: 1, state: Data([2]), message: target,
                                                groupRoom: "room", roomStanzaID: "stanza", groupMembers: ["alice@x", "self"])
        let shown = target.applying(try await store.events(accountID: "self", chatID: "room", messageID: "target"))
        let last = try await store.chats(accountID: "self").first?.lastMessage
        for message in [shown, last] { #expect(message?.isRetracted == true && message?.isModerated == true && message?.body == "") }
        #expect(try await store.pendingNotifications(accountID: "self").candidates.allSatisfy(\.isRetracted))
    }
}

// In a room an unsend names the message by the room's ID and an edit by the sender's.
@Test func aNewerRoomEditReplacesAReturnedUnsend() async throws {
    try await withGroupStore { store in
        try await store.saveEncryptionState(accountID: "self", expectedRevision: nil, data: Data([1]))
        let own = StoredMessage(id: "own", accountID: "self", chatID: "room", senderID: "self", body: "First", isOutgoing: true, encryptionProfile: "modern",
                                wireID: MessageEvent.roomReference(sender: "self", id: "origin"))
        try await store.commitEncryptedIncoming(accountID: "self", sender: "self", digest: "1", expectedRevision: 1, state: Data([2]), message: own,
                                                groupRoom: "room", roomStanzaID: "stanza")
        for (id, kind, body, at) in [("unsend", StoredUpdate.Kind.retraction, "", 200.0), ("edit", .correction, "Second", 300)] {
            try await store.enqueueMessageUpdate(accountID: "self", id: id, kind: kind, chatID: "room", targetMessageID: "own", body: body,
                                                 createdAt: Date(timeIntervalSince1970: at))
            guard kind == .retraction else { continue }
            try await store.sealQueuedUpdate(accountID: "self", updateID: id, wire: Data(id.utf8))
            _ = try #require(await store.claimNextUpdate(accountID: "self", updateIDs: [id]))
            #expect(try await store.rejectOutgoing(accountID: "self", chatID: "room", wireID: id, rejection: "forbidden")?.revision?.rejection == "forbidden")
        }
        #expect(try await store.returnedRevisions(accountID: "self", chatID: "room").isEmpty)
    }
}

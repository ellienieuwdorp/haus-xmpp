import CryptoKit
import Foundation
import MessageStore
import MessagingCore
import XMPPProtocol

// Stored as received and sent messages would be, so every part of a bubble shows; nothing is sent or fetched.
enum DemoSamples {
    static let account = "preview.local"
    static let alex = "alex@preview.local"
    static let maya = "maya@preview.local"
    static let notes = "notes@preview.local"

    // `-demo-screenshots` (Debug) shows the chats without the list's caption and the evening's media messages.
    static let forScreenshots: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-demo-screenshots")
        #else
        false
        #endif
    }()

    // 09:38 on the latest day that has passed it, so the list shows a time, "Yesterday" and weekdays.
    static func morning(now: Date = .now, calendar: Calendar = .current) -> Date {
        let today = calendar.date(bySettingHour: 9, minute: 38, second: 0, of: now) ?? now
        return today.addingTimeInterval(120) <= now ? today : calendar.date(byAdding: .day, value: -1, to: today) ?? today
    }

    static func day(_ days: Int, _ hour: Int, _ minute: Int, from morning: Date, calendar: Calendar = .current) -> Date {
        let day = calendar.date(byAdding: .day, value: days, to: morning) ?? morning
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
    }

    // `-demo-group-removed` shows the sample group after a kick, `-demo-group-banned` after a ban,
    // `-demo-group-refused` after a join the room refused, `-demo-group-left` after leaving on another device.
    static func removalApplied(to group: GroupChatState) -> GroupChatState {
        var group = group
        group.subject = "Ridge walk on Saturday. Meet at the north car park at nine and bring water."
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-demo-group-removed") { group.noteRemoval(.kicked) }
        if arguments.contains("-demo-group-banned") { group.noteRemoval(.banned) }
        if arguments.contains("-demo-group-left") { group.noteRemoval(.left) }
        if arguments.contains("-demo-group-refused") { group.noteJoinFailure(XMPPGroupJoinFailure.refused(condition: "service-unavailable")) }
        return group
    }

    static func lastSeen(_ chat: String) -> LastSeen? {
        switch chat {
        case alex: .online
        case maya: .lastSeen(day(-1, 21, 5, from: morning()))
        default: nil
        }
    }

    #if DEBUG
    @MainActor static func writeContacts(to store: MessageStore, tracker: LastSeenTracker, morning: Date) async throws {
        if ProcessInfo.processInfo.arguments.contains("-demo-roster") {
            let contact = XMPPRosterItem(jid: "river@preview.local", subscription: .both, name: "Zoë García")
            tracker.applyRoster([contact], replacesAll: true)
            _ = try await store.savePeerNames(accountID: account, from: .roster, [contact.jid: contact.name])
        }
        try await writeAlbumReactions(to: store, morning: morning)
        guard ProcessInfo.processInfo.arguments.contains("-demo-request") else { return }
        let robin = "robin@preview.local", sentAt = morning.addingTimeInterval(90)
        try await store.openChat(accountID: account, chatID: robin, senderID: robin, isOutgoing: false, sentAt: sentAt)
        try await store.insertMessage(StoredMessage(id: "sample-request", accountID: account, chatID: robin, senderID: robin,
                                                    body: "Hi! We met at the trail day. Is this you?", sentAt: sentAt, isOutgoing: false))
    }
    #endif

    // `-demo-unread` leaves a few unread messages in two chats, `-demo-unread-many` forty in Alex's, several screens of them.
    static func writeUnread(to store: MessageStore, morning: Date) async throws {
        let arguments = ProcessInfo.processInfo.arguments
        var unread: [(chat: String, body: String)] = []
        if arguments.contains("-demo-unread") {
            unread += [(maya, "Also, bring the map 🗺️"), (maya, "The trail opens at nine."), (alex, "Bringing pastries 🥐")]
        }
        if arguments.contains("-demo-unread-many") {
            unread += (1...40).map {
                (alex, "Unread message \($0)" + ($0.isMultiple(of: 5) ? ", with a second sentence so some bubbles wrap onto another line." : ""))
            }
        }
        for (index, message) in unread.enumerated() {
            try await store.insertMessage(StoredMessage(id: "sample-unread-\(index)", accountID: account, chatID: message.chat, senderID: message.chat,
                                                        body: message.body, sentAt: morning.addingTimeInterval(60 + Double(index)), isOutgoing: false))
        }
    }

    static func write(to store: MessageStore, files: AttachmentFiles?, avatarRoot: URL?, morning: Date) async throws -> String? {
        func minutes(_ value: Double) -> Date { morning.addingTimeInterval(value * 60) }
        func message(_ id: String, in chat: String, outgoing: Bool, _ body: String, at date: Date, starred: Bool = false, reply: MessageReply? = nil,
                     attachment: StoredAttachment? = nil, preview: StoredLinkPreview? = nil) -> StoredMessage {
            // A wire ID lets sample messages carry receipts and reactions, and own ones be unsent or edited (projection
            // only).
            StoredMessage(id: id, accountID: account, chatID: chat, senderID: outgoing ? account : chat, body: body, sentAt: date, isOutgoing: outgoing,
                          isStarred: starred, reply: reply, wireID: id, attachment: attachment, linkPreview: preview)
        }

        let photo = DemoArt.lakePhotoJPEG() ?? Data()
        let attachment = StoredAttachment(name: "boathouse.jpg", mediaType: "image/jpeg", size: photo.count, width: 1200, height: 600,
                                          hash: Data.sha256(photo).hexString,
                                          secret: Data([0])) // never opened: the file is already in the cache
        if let files, !photo.isEmpty { try files.write(photo, to: files.cacheURL(attachment, messageID: "sample-alex-photo")) }
        let cafe = "https://example.org/cafe"
        let thumbnail = DemoArt.cafeThumbnailJPEG()
        let alexMessages = try await mediaMessages(files: files, morning: morning) + [
            message("sample-alex-0", in: alex, outgoing: false, "Found a quiet spot by the water 🌅", at: minutes(-57)),
            message("sample-alex-photo", in: alex, outgoing: false, "", at: minutes(-56.8), attachment: photo.isEmpty ? nil : attachment),
            message("sample-alex-1", in: alex, outgoing: true, "Is that the old boathouse? It looks so calm.", at: minutes(-51),
                    reply: MessageReply(messageID: "sample-alex-photo", senderID: alex, body: attachment.quoteLabel, wireID: "sample-alex-photo",
                                        mediaType: attachment.mediaType)),
            message("sample-alex-2", in: alex, outgoing: false, "It’s a café now. Coffee tomorrow? \(cafe)", at: minutes(-49), starred: true,
                    preview: StoredLinkPreview(url: cafe, title: "The Boathouse Café", summary: "Coffee and cardamom buns.",
                                               imageData: thumbnail, imageType: thumbnail.map { _ in "image/jpeg" }, imageAlt: "A cup of coffee",
                                               source: .sender)),
            message("sample-alex-3", in: alex, outgoing: true, "That sounds perfect. Around ten?", at: minutes(-6)),
            message("sample-alex-5", in: alex, outgoing: true, "See you there!", at: minutes(0)),
        ]
        let mayaMessages = [
            message("sample-maya-0", in: maya, outgoing: false, "A little reminder to take the scenic route.", at: day(-1, 19, 12, from: morning)),
            message("sample-maya-1", in: maya, outgoing: true, "Always. See you this weekend!", at: day(-1, 19, 20, from: morning)),
        ]
        let notesMessages = [
            message("sample-notes-0", in: notes, outgoing: false, "A place for the things worth keeping. Try starring this message.",
                    at: day(-2, 18, 30, from: morning)),
            message("sample-notes-1", in: notes, outgoing: true, "Starred things stay at the top of the list.", at: day(-2, 18, 31, from: morning)),
        ]
        // Each chat's sent messages show one receipt state: read (Alex), delivered (Maya), held by the server (notes).
        let chats: [(String, String, [StoredMessage], MessageEventKind?)] = [
            (alex, "Alex", alexMessages, .displayed), (maya, "Maya", mayaMessages, .delivered), (notes, "Notes to self", notesMessages, nil),
            (DemoLinkSamples.chatID, DemoLinkSamples.title, DemoLinkSamples.messages(account: account, start: day(-3, 17, 40, from: morning)), .displayed),
        ]
        for (chat, title, messages, receipt) in chats {
            try await store.upsertChat(accountID: account, chatID: chat, title: title)
            for message in messages {
                try await store.insertMessage(message)
                guard message.isOutgoing, let receipt, let wireID = message.wireID else { continue }
                try await store.recordReceipt(accountID: account, event: MessageEvent(id: message.id + "-receipt", chatID: chat, actorID: chat, targetWireID: wireID,
                                                                                    kind: receipt, payload: "{}", updatedAt: message.sentAt.addingTimeInterval(30)))
            }
        }
        try await store.recordReaction(accountID: account, reaction: AuthenticatedReaction(id: "sample-reaction-own", chatID: alex, actorID: account,
                                                                                           targetWireID: "sample-alex-photo", reactions: ["❤️"], updatedAt: minutes(-51)))
        try await store.recordReaction(accountID: account, reaction: AuthenticatedReaction(id: "sample-reaction-alex", chatID: alex, actorID: alex,
                                                                                           targetWireID: "sample-alex-3", reactions: ["👍"], updatedAt: minutes(-5)))

        guard let avatarRoot else { return nil }
        func avatar(_ art: DemoArt.Avatar) throws -> String? {
            guard let data = DemoArt.avatarPNG(art) else { return nil }
            let hash = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
            try AvatarStore.save(data, root: avatarRoot, account: account, hash: hash)
            return hash
        }
        for (chat, art) in [(alex, DemoArt.Avatar.alex), (maya, .maya), (notes, .notes), (DemoLinkSamples.chatID, .sam)] {
            try await store.setAvatarHash(accountID: account, chatID: chat, hash: try avatar(art))
        }
        return try avatar(.own)
    }
}

#if DEBUG
extension DemoSamples {
    // 250 messages, or `-demo-long-count`. With -demo-tall, message 200 runs to 80 lines, taller than a window, for
    // scroll checks inside it.
    static func writeHistory(to store: MessageStore, account: String) async throws {
        let arguments = ProcessInfo.processInfo.arguments
        let chatID = "history@preview.local", usual = 250
        let count = max(usual, UserDefaults.standard.integer(forKey: "demo-long-count")), tall = arguments.contains("-demo-tall")
        let newest = Date(timeIntervalSince1970: 1_789_315_000), spacing: TimeInterval = count > usual ? 1_200 : 60
        try await store.upsertChat(accountID: account, chatID: chatID, title: "History")
        for index in 1...count {
            let isOutgoing = index.isMultiple(of: 3)
            var body = "History message \(index)" + (index.isMultiple(of: 7) ? ", with a second sentence so some bubbles wrap onto another line." : "")
            if tall, index == 200 { body += (1...80).map { "\nLine \($0) of a message taller than the window." }.joined() }
            if count > usual, index == 40 { body = "Crème brûlée at the lighthouse café, the evening it opened" }
            let message = StoredMessage(id: "sample-history-\(index)", accountID: account, chatID: chatID, senderID: isOutgoing ? account : chatID,
                                        body: body, sentAt: newest.addingTimeInterval(TimeInterval(index - count) * spacing),
                                        isOutgoing: isOutgoing, wireID: isOutgoing ? nil : "history-wire-\(index)")
            try await store.insertMessage(message)
        }
    }

    static func writeFailures(to store: MessageStore, account: String, morning: Date) async throws {
        let file = StoredAttachment(name: "boathouse-plan.pdf", mediaType: "application/pdf", size: 48_213,
                                    hash: String(repeating: "0", count: 64), secret: Data([0]),
                                    url: "https://upload.example.org/boathouse-plan.pdf", uploadState: .uploaded)
        func own(_ index: Int, _ body: String, _ attachment: StoredAttachment? = nil) -> StoredMessage {
            let id = "sample-failed-\(index)"
            return StoredMessage(id: id, accountID: account, chatID: alex, senderID: account, body: body,
                                 sentAt: morning.addingTimeInterval(TimeInterval(10 + index)), isOutgoing: true, wireID: id, attachment: attachment)
        }
        let failed = [(own(0, "Did the photo come through?"), "service-unavailable"), (own(1, "", file), MessageStore.encryptionResetRejection)]
        for (message, rejection) in failed {
            try await store.enqueueOutgoing(message)
            guard let submission = try await store.claimNextOutgoing(accountID: account, messageIDs: [message.id]) else { continue }
            try await store.finishOutgoingSubmission(submission)
            try await store.rejectOutgoing(accountID: account, chatID: message.chatID, wireID: message.id, rejection: rejection)
        }
        let delivered = try await store.messages(accountID: account, chatID: alex)
            .last { $0.isOutgoing && $0.transportState == nil && $0.wireID != nil }
        guard let delivered else { return }
        let unsend = "sample-unsend"
        try await store.enqueueMessageUpdate(accountID: account, id: unsend, kind: .retraction, chatID: alex, targetMessageID: delivered.id)
        try await store.sealQueuedUpdate(accountID: account, updateID: unsend, wire: Data([0]))
        _ = try await store.claimNextUpdate(accountID: account, updateIDs: [unsend])
        try await store.rejectOutgoing(accountID: account, chatID: alex, wireID: unsend, rejection: "remote-server-timeout")
    }
}
#endif

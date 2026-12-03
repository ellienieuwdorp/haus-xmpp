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

    // 09:38 on the latest day that has passed it, so the list shows a time, "Yesterday" and weekdays.
    static func morning(now: Date = .now, calendar: Calendar = .current) -> Date {
        let today = calendar.date(bySettingHour: 9, minute: 38, second: 0, of: now) ?? now
        return today.addingTimeInterval(120) <= now ? today : calendar.date(byAdding: .day, value: -1, to: today) ?? today
    }

    static func day(_ days: Int, _ hour: Int, _ minute: Int, from morning: Date, calendar: Calendar = .current) -> Date {
        let day = calendar.date(byAdding: .day, value: days, to: morning) ?? morning
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
    }

    // `-demo-group-removed` shows the sample group after a kick, `-demo-group-banned` after a ban.
    static func removalApplied(to group: GroupChatState) -> GroupChatState {
        var group = group
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-demo-group-removed") { group.noteRemoval(.kicked) }
        if arguments.contains("-demo-group-banned") { group.noteRemoval(.banned) }
        return group
    }

    static func lastSeen(_ chat: String) -> LastSeen? {
        switch chat {
        case alex: .online
        case maya: .lastSeen(day(-1, 21, 5, from: morning()))
        default: nil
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
        let alexMessages = [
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

extension DemoSamples {
    // The samples, then in Debug builds the chats, pins and tips that `-demo-many-chats`, `-demo-note-to-self`,
    // `-demo-pins`, `-demo-many-pins` and `-demo-pin-suggestion` ask for.
    @MainActor static func writeWithPins(to store: MessageStore, files: AttachmentFiles?, avatarRoot: URL?, morning: Date,
                              tips: UserDefaults) async throws -> String? {
        let ownAvatar = try await write(to: store, files: files, avatarRoot: avatarRoot, morning: morning)
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        try await pin(in: store, morning: morning, arguments: arguments)
        if arguments.contains("-demo-pin-suggestion") { suggestPin(alex, tips: tips, morning: morning) }
        #endif
        return ownAvatar
    }

    #if DEBUG
    // `-demo-note-to-self` adds the account's own chat with a saved note and one kept on this device. `-demo-pins` adds
    // it too and pins Maya, the sample group (with `-demo-group`) and Note to Self; `-demo-many-pins` adds chats up to
    // the pin limit, so the dock scrolls.
    private static func pin(in store: MessageStore, morning: Date, arguments: [String]) async throws {
        if arguments.contains("-demo-many-chats") { try await writeManyChats(to: store, morning: morning) }
        let pinsSamples = arguments.contains("-demo-pins") || arguments.contains("-demo-many-pins")
        if pinsSamples || arguments.contains("-demo-note-to-self") { try await writeNoteToSelf(to: store, morning: morning) }
        guard pinsSamples else { return }
        var pins = [maya, OwnDeviceReview.sampleRoom, account]
        if arguments.contains("-demo-group") {
            try await store.createChatIfMissing(accountID: account, chatID: OwnDeviceReview.sampleRoom, title: "Trail crew")
        }
        if arguments.contains("-demo-many-pins") {
            pins += [DemoLinkSamples.chatID, notes]
            let extra = [("jonas", "Jonas", "Can you send the photos from Saturday?"), ("mum", "Mum", "Call me when you land"),
                         ("priya", "Priya", "Ha, that’s perfect"), ("lena", "Lena", "Lovely, thank you!")]
            for (index, (local, name, body)) in extra.enumerated() {
                let chat = "\(local)@preview.local"
                try await store.upsertChat(accountID: account, chatID: chat, title: name)
                try await store.insertMessage(StoredMessage(id: "sample-pin-\(index)", accountID: account, chatID: chat, senderID: chat, body: body,
                                                            sentAt: day(-4 - index, 12, 0, from: morning), isOutgoing: false))
                pins.append(chat)
            }
            // Alex, unread with `-demo-unread`, stands past the carousel's edge, so the edge marker counts it.
            pins.insert(alex, at: pins.count - 1)
        }
        let stored = try await store.chats(accountID: account)
        let chats = Set(stored.map(\.id))
        for chat in pins where chats.contains(chat) { _ = try await store.pin(accountID: account, chatID: chat) }
    }

    // `-demo-pin-suggestion`: a fresh tip record with the chat opened on the last three days, so the card shows at zero pins.
    @MainActor private static func suggestPin(_ chat: String, tips defaults: UserDefaults, morning: Date) {
        defaults.removeObject(forKey: PinTipsStore.key(account))
        var tips = PinTipsStore(account: account, defaults: defaults)
        for days in -2...0 {
            tips.now = { day(days, 9, 0, from: morning) }
            tips.recordOpen(chat)
        }
    }

    // `-demo-many-chats`: enough older chats that the list scrolls under the dock.
    private static func writeManyChats(to store: MessageStore, morning: Date) async throws {
        let chats = [("ruben", "Ruben", "See you at the market"), ("dad", "Dad", "The boiler man comes at eight"),
                     ("kasia", "Kasia", "Sent you the invoice"), ("tom", "Tom", "Haha, yes"), ("ines", "Inès", "Running ten minutes late"),
                     ("omar", "Omar", "Thanks again for dinner"), ("bea", "Bea", "Did you see the match?"), ("theo", "Theo", "I’ll bring the ladder"),
                     ("noor", "Noor", "Photos are up"), ("felix", "Felix", "Same time next week?")]
        for (index, (local, name, body)) in chats.enumerated() {
            let chat = "\(local)@preview.local"
            try await store.upsertChat(accountID: account, chatID: chat, title: name)
            try await store.insertMessage(StoredMessage(id: "sample-many-\(index)", accountID: account, chatID: chat, senderID: chat, body: body,
                                                        sentAt: day(-9 - index, 18, 0, from: morning), isOutgoing: false))
        }
    }

    // The sample account's address is a bare domain, so Note to Self is the chat with that address.
    private static func writeNoteToSelf(to store: MessageStore, morning: Date) async throws {
        try await store.upsertChat(accountID: account, chatID: account, title: account)
        let samples = [("sample-self-0", "Bike shed code is 4417", day(-1, 20, 4, from: morning), nil as String?),
                     ("sample-self-1", "Passport renewal: book before March", day(0, 8, 15, from: morning), StoredMessage.keptOnThisDevice)]
        for (id, body, sentAt, profile) in samples {
            try await store.insertMessage(StoredMessage(id: id, accountID: account, chatID: account, senderID: account, body: body, sentAt: sentAt,
                                                        isOutgoing: true, encryptionProfile: profile, wireID: profile == nil ? id : nil))
        }
    }
    #endif
}

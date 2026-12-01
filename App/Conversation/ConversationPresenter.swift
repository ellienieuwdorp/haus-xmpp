import Foundation
import MessageStore
import OMEMO
import XMPPProtocol

// The presenter only reads, so a view built on it observes exactly the model properties it touches.
@MainActor
protocol ConversationSource: AnyObject {
    var accountID: String { get }
    var isDemo: Bool { get }
    var messages: [ChatMessage] { get }
    var messagesLoadedFor: String? { get }
    var messageReactions: [String: [AuthenticatedReaction]] { get }
    var messageReceipts: [String: MessageEventKind] { get }
    var attachmentFiles: [String: URL] { get }
    var attachmentDownloads: [String: AttachmentDownloadState] { get }
    var linkPreviews: [String: FetchedLinkPreview] { get }
    var linkPreviewUploadHosts: Set<String> { get }
    var encryptionOverview: EncryptionOverview? { get }
    var openChatTyping: [String]? { get }
    func isGroup(_ chatID: String) -> Bool
    func canSend(to chatID: String) -> Bool
    func canReact(to message: StoredMessage) -> Bool
    func canRevise(_ message: StoredMessage) -> Bool
    func isBackfilling(chat: String) -> Bool
    func isBlocked(_ chatID: String) -> Bool
    // Fetches start when a message is displayed, never at insert time.
    func linkPreviewDisplayed(_ messageID: String)
    func mayFetchLinkPreview(for message: StoredMessage) -> Bool
}

// Rebuilt with each view update, so nothing here is cached or can go stale.
@MainActor
struct ConversationPresenter {
    let source: any ConversationSource
    let chatID: String
    private let currentTitle: () -> String
    var searchTerm: String
    var starredOnly: Bool
    var showingSearch: Bool

    // `title` is an autoclosure so a view that never shows an author line does not observe the chat list.
    init(source: any ConversationSource, chatID: String, title: @escaping @autoclosure () -> String,
         searchTerm: String = "", starredOnly: Bool = false, showingSearch: Bool = false) {
        self.source = source
        self.chatID = chatID
        currentTitle = title
        self.searchTerm = searchTerm
        self.starredOnly = starredOnly
        self.showingSearch = showingSearch
    }

    var title: String { currentTitle() }

    var isGroup: Bool { source.isGroup(chatID) }

    var messages: [ChatMessage] {
        source.messages.filter { message in
            (!starredOnly || message.isStarred) && (searchTerm.isEmpty || message.body.localizedCaseInsensitiveContains(searchTerm))
        }
    }

    func authorName(_ sender: String) -> String {
        sender == source.accountID ? "you" : (isGroup ? sender : title)
    }

    // A quote's author line stands alone, so it is capitalized; a quote without an author has none.
    private func quoteAuthor(_ sender: String) -> String {
        sender.isEmpty ? "" : (sender == source.accountID ? "You" : authorName(sender))
    }

    var newestEditable: ChatMessage? {
        source.messages.last { $0.chatID == chatID && !$0.body.isEmpty && source.canRevise($0) }
    }

    var emptyNotice: (title: String, systemImage: String)? {
        Self.emptyNotice(isEmpty: messages.isEmpty, loadedFor: source.messagesLoadedFor, chatID: chatID, searchTerm: searchTerm, starredOnly: starredOnly)
    }

    // Blank, not empty, while this chat's first page is pending or the loaded page is still another chat's.
    static func emptyNotice(isEmpty: Bool, loadedFor: String?, chatID: String, searchTerm: String,
                            starredOnly: Bool) -> (title: String, systemImage: String)? {
        guard isEmpty, loadedFor == chatID else { return nil }
        if !searchTerm.isEmpty { return ("No matching messages", "magnifyingglass") }
        return starredOnly ? ("No starred messages", "star") : ("No messages yet", "bubble.left")
    }

    // Search and the starred filter show a slice of history, so they show no loading cell.
    var loadingEarlier: Bool { !showingSearch && !starredOnly && source.isBackfilling(chat: chatID) }

    var timelineMessages: [TimelineMessage] {
        let messages = messages
        let retracted = Set(source.messages.lazy.filter(\.isRetracted).map(\.id))
        let quotations = quotations(in: messages)
        let quoted = Set(messages.lazy.compactMap { $0.reply?.messageID }).union(quotations.values.map(\.reply.messageID))
        var sources: [String: ChatMessage] = [:]
        if !quoted.isEmpty {
            for loaded in source.messages where quoted.contains(loaded.id) { sources[loaded.id] = loaded }
        }
        return messages.map { timelineMessage($0, quotation: quotations[$0.id], retracted: retracted, sources: sources) }
    }

    // The quotation a reply without an XEP-0461 reference opens its body with, and the text after it. In a direct chat
    // only the two people in it can be quoted, since any other author would show as the chat's title.
    static func quotation(in message: ChatMessage, accountID: String, chatID: String, isGroup: Bool) -> (author: String, quote: String, rest: String)? {
        guard message.reply == nil, message.attachment == nil, let parts = ReplyQuotation.split(message.body), !parts.rest.isEmpty,
              isGroup || parts.author == accountID || parts.author == chatID else { return nil }
        return parts
    }

    // A plain quote (Conversations' style) when the body does not open with our quotation at all.
    static func plainQuotation(in message: ChatMessage) -> (quote: String, rest: String)? {
        guard message.reply == nil, message.attachment == nil, ReplyQuotation.split(message.body) == nil else { return nil }
        return ReplyQuotation.splitPlain(message.body)
    }

    static func shownBody(of message: ChatMessage, accountID: String, isGroup: Bool) -> String {
        quotation(in: message, accountID: accountID, chatID: message.chatID, isGroup: isGroup)?.rest ?? plainQuotation(in: message)?.rest ?? message.body
    }

    private func quotations(in messages: [ChatMessage]) -> [String: (reply: MessageReply, body: String)] {
        var found: [String: (reply: MessageReply, body: String)] = [:]
        var plain: [String: (quote: String, rest: String)] = [:]
        for message in messages {
            if let shown = quotation(in: message) {
                found[message.id] = shown
            } else if let parts = Self.plainQuotation(in: message) {
                plain[message.id] = parts
            }
        }
        guard !plain.isEmpty else { return found }
        // A plain quote names no author: it links to the newest earlier loaded message with the same words, as the
        // quoting client copied them, and has no author when none is loaded.
        var whole: [String: ChatMessage] = [:], replies: [String: ChatMessage] = [:]
        for loaded in source.messages where loaded.chatID == chatID {
            if let parts = plain[loaded.id] {
                let shown = ReplyQuotation.reply(in: parts.quote)
                let target = whole[Self.quoteKey(parts.quote)] ?? replies[Self.quoteKey(shown)]
                found[loaded.id] = (MessageReply(messageID: target?.id ?? "", senderID: target?.senderID ?? "", body: shown,
                                                 mediaType: target?.attachment?.mediaType), parts.rest)
            }
            guard !loaded.body.isEmpty, loaded.unreadableReason == nil else { continue }
            whole[Self.quoteKey(loaded.body)] = loaded
            replies[Self.quoteKey(ReplyQuotation.reply(in: loaded.body))] = loaded
        }
        return found
    }

    // Conversations quotes a body with each line trimmed and lines already quoted twice left out.
    private static func quoteKey(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in line.first != ">" || line.dropFirst().drop { $0 == " " }.first != ">" }
            .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    // Quotes the newest earlier loaded message with the same author and words, or no message when none is loaded.
    private func quotation(in message: ChatMessage) -> (reply: MessageReply, body: String)? {
        guard let parts = Self.quotation(in: message, accountID: source.accountID, chatID: chatID, isGroup: isGroup) else { return nil }
        let target = source.messages.last {
            $0.id != message.id && $0.chatID == chatID && $0.senderID == parts.author && $0.sentAt <= message.sentAt && $0.quoteText == parts.quote
        }
        return (MessageReply(messageID: target?.id ?? "", senderID: parts.author, body: parts.quote, mediaType: target?.attachment?.mediaType), parts.rest)
    }

    // The still's slot comes from the reply snapshot's media type, so the bubble does not widen when the file
    // downloads or an earlier page loads.
    private func quoteStill(of reply: MessageReply, sources: [String: ChatMessage]) -> TimelineAttachment? {
        let source = sources[reply.messageID]
        guard let mediaType = reply.mediaType ?? source?.attachment?.mediaType,
              mediaType.hasPrefix("image/") || mediaType.hasPrefix("video/") else { return nil }
        return TimelineAttachment(name: source?.attachment?.name ?? "", mediaType: mediaType, size: source?.attachment?.size ?? 0,
                                  width: source?.attachment?.width, height: source?.attachment?.height,
                                  localURL: source?.attachment == nil ? nil : self.source.attachmentFiles[reply.messageID])
    }

    private func timelineMessage(_ message: ChatMessage, quotation: (reply: MessageReply, body: String)?, retracted: Set<String>,
                                 sources: [String: ChatMessage]) -> TimelineMessage {
        var counts: [String: Int] = [:]
        var selected: Set<String> = []
        for update in source.messageReactions[message.id] ?? [] {
            for emoji in update.reactions {
                counts[emoji, default: 0] += 1
                if update.actorID == source.accountID { selected.insert(emoji) }
            }
        }
        let emoji = counts.keys.sorted {
            let left = ReactionEmojiMemory.quickDefaults.firstIndex(of: $0) ?? Int.max
            let right = ReactionEmojiMemory.quickDefaults.firstIndex(of: $1) ?? Int.max
            return left == right ? $0 < $1 : left < right
        }
        let reply = message.reply ?? quotation?.reply
        // A quote keeps its snapshot text unless the quoted message has since been unsent.
        let quotedUnsent = reply.map { retracted.contains($0.messageID) } ?? false
        if let unreadable = message.unreadableReason {
            // An own send from another device keeps its server-held check (receipts cannot project onto it); an
            // incoming one shows no status.
            return TimelineMessage(id: message.id, body: "", isOutgoing: message.isOutgoing, isStarred: message.isStarred,
                                   sentAt: message.sentAt, status: status(message), author: isGroup && !message.isOutgoing ? message.senderID : nil,
                                   unreadable: unreadable)
        }
        let canRevise = source.canRevise(message)
        var shown = TimelineMessage(id: message.id, body: quotation?.body ?? message.body, isOutgoing: message.isOutgoing, isStarred: message.isStarred,
                               attachment: message.attachment.map { TimelineAttachment(name: $0.name, mediaType: $0.mediaType, size: $0.size, width: $0.width, height: $0.height,
                                                                                       localURL: source.attachmentFiles[message.id],
                                                                                       download: source.attachmentDownloads[message.id] ?? .loading) },
                               sentAt: message.sentAt, status: status(message),
                               failure: message.transportState == .failed ? message.rejection.map { RejectionCopy.reason($0, isGroup: isGroup) } : nil,
                               reply: reply.map { TimelineReply(author: quoteAuthor($0.senderID),
                                                                body: quotedUnsent ? "Message unsent" : $0.body,
                                                                thumbnail: quotedUnsent ? nil : quoteStill(of: $0, sources: sources),
                                                                messageID: $0.messageID.isEmpty ? nil : $0.messageID) },
                               securityNotice: !source.isDemo && message.encryptionProfile == nil ? "Not encrypted" : nil,
                               reactions: message.isRetracted ? [] : emoji.map { TimelineReaction(emoji: $0, count: counts[$0]!, isSelected: selected.contains($0)) },
                               canReact: !message.isRetracted && source.canReact(to: message),
                               reactionUnavailableReason: message.isRetracted ? nil : reactionUnavailableReason(message),
                               author: isGroup && !message.isOutgoing ? message.senderID : nil,
                               isRetracted: message.isRetracted, isEdited: message.isEdited, canEdit: canRevise && !message.body.isEmpty, canUnsend: canRevise,
                               canReport: !isGroup && !message.isOutgoing && !message.isRetracted && !source.isBlocked(chatID))
        (shown.linkPreview, shown.wantsLinkPreview) = linkPreview(for: message)
        return shown
    }

    // A carried preview shows while its link is still in the body. Our cache never shows on our own messages (the peer
    // got only what they carried), a non-contact's, or with the setting off, even when another message fetched it.
    private func linkPreview(for message: ChatMessage) -> (preview: TimelineLinkPreview?, wanted: Bool) {
        guard message.attachment == nil, !message.isRetracted, message.unreadableReason == nil else { return (nil, false) }
        let links = LinkScan.previewableURLs(in: message.body, uploadHosts: source.linkPreviewUploadHosts)
        guard let first = links.first else { return (nil, false) }
        if let carried = message.linkPreview, let url = links.first(where: { $0.absoluteString == carried.url }),
           let host = LinkDetection.displayHost(for: url) {
            let size = carried.imageData.flatMap { LinkScan.pixelSize(of: $0) }
            // Neither a title nor a readable image: nothing to draw, and nothing to fetch either, since it carried one.
            guard carried.title != nil || size != nil else { return (nil, false) }
            return (TimelineLinkPreview(url: url, host: host, title: carried.title, summary: carried.summary,
                                        image: size == nil ? nil : carried.imageData.map(TimelineLinkPreview.Image.data), imageAlt: carried.imageAlt,
                                        variant: TimelineLinkPreview.variant(imageWidth: size?.width, imageHeight: size?.height),
                                        imageAspectRatio: size.map { Double($0.width) / Double($0.height) }), false)
        }
        guard source.mayFetchLinkPreview(for: message) else { return (nil, false) }
        guard let fetched = source.linkPreviews[LinkDetection.cacheKey(for: first)], fetched.title != nil || fetched.imageFile != nil,
              let host = LinkDetection.displayHost(for: first) else { return (nil, true) }
        let size = fetched.imageFile == nil ? nil : fetched.imageWidth.flatMap { width in fetched.imageHeight.map { (width, $0) } }
        let variant = TimelineLinkPreview.variant(imageWidth: size?.0, imageHeight: size?.1)
        return (TimelineLinkPreview(url: first, host: host, title: fetched.title, summary: fetched.summary,
                                    image: variant == .text ? nil : fetched.imageFile.map(TimelineLinkPreview.Image.file), imageAlt: fetched.imageAlt,
                                    variant: variant, imageAspectRatio: variant == .text ? nil : size.map { Double($0.0) / Double($0.1) }), false)
    }

    var typing: TimelineTyping? {
        guard !showingSearch, !starredOnly, !NoteToSelf.isSelfChat(chatID, accountID: source.accountID),
              let names = source.openChatTyping, let first = names.first else { return nil }
        return TimelineTyping(author: isGroup ? names.map { ContactName.display(for: $0, title: nil) }.joined(separator: ", ") : nil, colorKey: first,
                              accessibilityLabel: TypingTracker.description(isGroup ? names : [title]))
    }

    // Own messages from the archive or a carbon have no outbox row: the server already holds them, so they start at
    // the single check. A note to self never climbs past it: once the server holds it, it is saved.
    private func status(_ message: ChatMessage) -> TimelineMessage.Status? {
        guard message.isOutgoing else { return nil }
        if message.isKeptOnThisDevice { return .keptOnThisDevice }
        let transport = message.transportState ?? .serverAccepted
        guard transport == .serverAccepted else { return TimelineMessage.Status(rawValue: transport.rawValue) }
        if NoteToSelf.isSelfChat(chatID, accountID: source.accountID) { return .saved }
        switch source.messageReceipts[message.id] {
        case .displayed?: return .displayed
        case .delivered?: return .delivered
        default: return .serverAccepted
        }
    }

    private func reactionUnavailableReason(_ message: ChatMessage) -> String? {
        guard !source.canReact(to: message) else { return nil }
        if source.isDemo { return "Sample messages can't be reacted to" }
        if message.isKeptOnThisDevice { return "This note is only on this \(ThisDevice.noun)" }
        guard message.encryptionProfile == "modern" || message.encryptionProfile == "legacy" else { return "This message isn't encrypted" }
        if isGroup { return source.canSend(to: chatID) ? "This message has no group identity yet" : "Join the group to react" }
        guard let overview = source.encryptionOverview else { return "Checking \(title)'s encryption version…" }
        if overview.profile == .modern, !message.wireIDAuthenticated { return "This message has no authenticated identity" }
        return message.wireID == nil ? "This message has no identity to react to" : "Reactions aren't available for this message"
    }

    // XEP-0333 makes a marker cover everything before it. A placeholder has no wire ID, so the peer hears about the
    // newest readable received message, while the read pointer goes to the newest received message of any kind.
    func marksDisplayed(_ id: String) -> Bool {
        id == source.messages.last(where: { !$0.isOutgoing && $0.unreadableReason == nil })?.id
            || id == source.messages.last(where: { !$0.isOutgoing })?.id
    }
}

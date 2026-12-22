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
    var timelineListing: TimelineListing { get }
    var timelineResults: TimelineFilter.Results? { get }
    var isSearchSlow: Bool { get }
    var messageReactions: [String: [AuthenticatedReaction]] { get }
    var messageReceipts: [String: MessageEventKind] { get }
    var attachmentFiles: [String: URL] { get }
    var attachmentDownloads: [String: AttachmentDownloadState] { get }
    var linkPreviews: [String: FetchedLinkPreview] { get }
    var linkPreviewUploadHosts: Set<String> { get }
    var encryptionOverview: EncryptionOverview? { get }
    var openChatTyping: [String]? { get }
    var openUnread: OpenChatUnread { get }
    func isGroup(_ chatID: String) -> Bool
    func names(in room: String, including people: [String]) -> [String: String]
    func canSend(to chatID: String) -> Bool
    func canReact(to message: StoredMessage) -> Bool
    func canRevise(_ message: StoredMessage) -> Bool
    func isBackfilling(chat: String) -> Bool
    func isBlocked(_ chatID: String) -> Bool
    func heldMessages(in chatID: String) -> Int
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

    // The whole chat stays until a first search has finished.
    private var results: TimelineFilter.Results? { searchTerm.isEmpty && !starredOnly ? nil : source.timelineResults }

    var listing: TimelineListing { results?.listing ?? source.timelineListing }

    var messages: [ChatMessage] { results?.page.messages ?? source.messages }

    private var known: [ChatMessage] {
        guard let results else { return source.messages }
        let listed = Set(results.page.messages.map(\.id))
        return (source.messages.filter { !listed.contains($0.id) } + results.page.messages).sorted { ChatLibraryCursor($0) < ChatLibraryCursor($1) }
    }

    func authorName(_ sender: String) -> String {
        sender == source.accountID ? "you" : (isGroup ? names([sender])[sender] ?? sender : title)
    }

    private func names(_ people: [String]) -> [String: String] { isGroup ? source.names(in: chatID, including: people) : [:] }

    // A quote's author line stands alone, so it is capitalized; a quote without an author has none.
    private func quoteAuthor(_ sender: String, names: [String: String]) -> String {
        sender.isEmpty ? "" : (sender == source.accountID ? "You" : names[sender] ?? authorName(sender))
    }

    var newestEditable: ChatMessage? {
        source.timelineListing.hasNewer ? nil : source.messages.last { $0.chatID == chatID && !$0.body.isEmpty && source.canRevise($0) }
    }

    var newestMessages: [TimelineMessage] {
        source.timelineListing.hasNewer ? [] : ConversationPresenter(source: source, chatID: chatID, title: title).timelineMessages
    }

    static func searchSummary(matches: Int, isWholeHistory: Bool) -> String? {
        guard matches > 0 else { return nil }
        if !isWholeHistory { return "\(matches.formatted()) found on this \(ThisDevice.noun)" }
        return matches == 1 ? "1 message found" : "\(matches.formatted()) messages found"
    }

    var searchStatus: String? {
        guard !searchTerm.isEmpty else { return nil }
        if source.isSearchSlow { return "Searching…" }
        return results.flatMap { Self.searchSummary(matches: $0.count, isWholeHistory: $0.isWholeHistory) }
    }

    var searchAnnouncement: String? { results == nil || searchTerm.isEmpty ? nil : searchStatus ?? emptyNotice?.title }

    // The loaded page can still belong to the previous chat.
    var emptyNotice: (title: String, systemImage: String)? {
        guard source.messagesLoadedFor == chatID, messages.isEmpty else { return nil }
        if let results {
            guard !results.query.term.isEmpty else { return ("No starred messages", "star") }
            return (results.isWholeHistory ? "No matching messages" : "No matches on this \(ThisDevice.noun)", "magnifyingglass")
        }
        let held = source.heldMessages(in: chatID)
        if held > 0 { return (held == 1 ? "An encrypted message is waiting" : "\(held) encrypted messages are waiting", "lock") }
        return ("No messages yet", "bubble.left")
    }

    // Search and the starred filter show a slice of history, so they show no loading cell.
    var loadingEarlier: Bool { !showingSearch && !starredOnly && source.isBackfilling(chat: chatID) }

    var timelineMessages: [TimelineMessage] {
        let messages = messages
        let known = known
        let quotations = quotations(in: messages, known: known)
        let quoted = Set(messages.lazy.compactMap { $0.reply?.messageID }).union(quotations.values.map(\.reply.messageID))
        let originals = QuotedMessages(named: quoted.subtracting([""]), in: known)
        let names = names(messages.map(\.senderID))
        return messages.map { timelineMessage($0, quotation: quotations[$0.id], originals: originals, names: names) }
    }

    // Reads the title, so a view built on it observes the chat list and a rename updates its rows.
    var timelineMessagesNamingContact: [TimelineMessage] {
        let name = isGroup ? nil : title, isResult = !showsWholeChat
        guard name != nil || isResult else { return timelineMessages }
        return timelineMessages.map { message in
            var message = message
            message.isResult = isResult
            if !message.isOutgoing { message.contactName = name }
            return message
        }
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

    private func quotations(in messages: [ChatMessage], known: [ChatMessage]) -> [String: (reply: MessageReply, body: String)] {
        var found: [String: (reply: MessageReply, body: String)] = [:]
        var plain: [String: (quote: String, rest: String)] = [:]
        for message in messages {
            if let shown = quotation(in: message, known: known) {
                found[message.id] = shown
            } else if let parts = Self.plainQuotation(in: message) {
                plain[message.id] = parts
            }
        }
        guard !plain.isEmpty else { return found }
        // A plain quote names no author: it links to the newest earlier loaded message with the same words, as the
        // quoting client copied them, and has no author when none is loaded.
        var whole: [String: ChatMessage] = [:], replies: [String: ChatMessage] = [:]
        for loaded in known where loaded.chatID == chatID {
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
    private func quotation(in message: ChatMessage, known: [ChatMessage]) -> (reply: MessageReply, body: String)? {
        guard let parts = Self.quotation(in: message, accountID: source.accountID, chatID: chatID, isGroup: isGroup) else { return nil }
        func matches(_ other: ChatMessage) -> Bool {
            other.id != message.id && other.chatID == chatID && other.senderID == parts.author && other.sentAt <= message.sentAt
                && other.quoteText == parts.quote
        }
        var target = known.last(where: matches)
        // Files without a caption all quote as their kind, so with several the quote names none of them.
        if let file = target, file.body.isEmpty, known.contains(where: { $0.id != file.id && matches($0) }) { target = nil }
        return (MessageReply(messageID: target?.id ?? "", senderID: parts.author, body: parts.quote, mediaType: target?.attachment?.mediaType), parts.rest)
    }

    // The still's slot comes from the reply snapshot's media type, so the bubble does not widen when the file
    // downloads or an earlier page loads.
    private func quoteStill(of reply: MessageReply, original: ChatMessage?) -> TimelineAttachment? {
        let file = original?.attachment
        guard let mediaType = reply.mediaType ?? file?.mediaType,
              mediaType.hasPrefix("image/") || mediaType.hasPrefix("video/") else { return nil }
        return TimelineAttachment(name: file?.name ?? "", mediaType: mediaType, size: file?.size ?? 0, width: file?.width, height: file?.height,
                                  localURL: file == nil ? nil : original.flatMap { source.attachmentFiles[$0.id] })
    }

    private func timelineMessage(_ message: ChatMessage, quotation: (reply: MessageReply, body: String)?,
                                 originals: QuotedMessages, names: [String: String]) -> TimelineMessage {
        var counts: [String: Int] = [:]
        var selected: Set<String> = []
        for update in (results?.page.reactions ?? source.messageReactions)[message.id] ?? [] {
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
        let quoted = message.isRetracted ? nil : message.reply ?? quotation?.reply
        // A quote keeps its snapshot text unless the quoted message has since been removed.
        let original = quoted.flatMap(originals.original)
        let quotedRemoval = original.flatMap { $0.isRetracted ? TimelineMessage.removal(isModerated: $0.isModerated) : nil }
        // A reference alone has no words to show until its original is stored.
        let reply = quoted.flatMap { (quotedRemoval ?? $0.body).isEmpty ? nil : $0 }
        if let unreadable = message.unreadableReason {
            // An own send from another device keeps its server-held check (receipts cannot project onto it); an
            // incoming one shows no status.
            return TimelineMessage(id: message.id, body: "", isOutgoing: message.isOutgoing, isStarred: message.isStarred,
                                   sentAt: message.sentAt, status: status(message), author: isGroup && !message.isOutgoing ? message.senderID : nil,
                                   authorName: names[message.senderID], unreadable: unreadable)
        }
        let canRevise = source.canRevise(message)
        var shown = TimelineMessage(id: message.id, body: quotation?.body ?? message.body, isOutgoing: message.isOutgoing, isStarred: message.isStarred,
                               attachment: message.attachment.map { TimelineAttachment(name: $0.name, mediaType: $0.mediaType, size: $0.size, width: $0.width, height: $0.height,
                                                                                       localURL: source.attachmentFiles[message.id],
                                                                                       download: source.attachmentDownloads[message.id] ?? .loading) },
                               sentAt: message.sentAt, status: status(message),
                               failure: (message.returnedRevision?.rejection ?? (message.transportState == .failed ? message.rejection : nil))
                                   .map { RejectionCopy.reason($0, isGroup: isGroup) },
                               returned: message.returnedRevision,
                               reply: reply.map { TimelineReply(author: quoteAuthor(original?.senderID ?? $0.senderID, names: names),
                                                                body: quotedRemoval ?? $0.body,
                                                                thumbnail: quotedRemoval != nil ? nil : quoteStill(of: $0, original: original),
                                                                messageID: original?.id ?? ($0.messageID.isEmpty ? nil : $0.messageID)) },
                               securityNotice: !source.isDemo && message.encryptionProfile == nil ? "Not encrypted" : nil,
                               reactions: message.isRetracted ? [] : emoji.map { TimelineReaction(emoji: $0, count: counts[$0]!, isSelected: selected.contains($0)) },
                               canReact: !message.isRetracted && source.canReact(to: message),
                               reactionUnavailableReason: message.isRetracted ? nil : reactionUnavailableReason(message),
                               author: isGroup && !message.isOutgoing ? message.senderID : nil, authorName: names[message.senderID],
                               isRetracted: message.isRetracted, isModerated: message.isModerated, isEdited: message.isEdited,
                               canEdit: canRevise && !message.body.isEmpty,
                               canUnsend: canRevise && message.returnedRevision.map { $0.body != nil } ?? true,
                               canReport: !isGroup && !message.isOutgoing && !message.isRetracted && !source.isBlocked(chatID))
        (shown.linkPreview, shown.wantsLinkPreview) = linkPreview(for: message)
        return shown
    }

    // A carried preview shows while its link is still in the body. One with nothing to draw is not fetched either, since
    // the message carried one.
    private func linkPreview(for message: ChatMessage) -> (preview: TimelineLinkPreview?, wanted: Bool) {
        let links = message.previewableLinks(uploadHosts: source.linkPreviewUploadHosts)
        guard let first = links.first else { return (nil, false) }
        if let url = links.first(where: { $0.absoluteString == message.linkPreview?.url }) {
            return (source.linkPreview(for: url, in: message), false)
        }
        let fetched = source.linkPreview(for: first, in: message)
        return (fetched, fetched == nil && source.linkPreviewToFetch(for: message) != nil)
    }

    var typing: TimelineTyping? {
        guard !showingSearch, !starredOnly, !source.timelineListing.hasNewer, let people = source.openChatTyping, let first = people.first else { return nil }
        let known = names(people), shown = isGroup ? people.map { known[$0] ?? $0 } : [title]
        return TimelineTyping(author: isGroup ? shown.joined(separator: ", ") : nil, colorKey: first, accessibilityLabel: TypingTracker.description(shown))
    }

    // Own messages from the archive or a carbon have no outbox row: the server already holds them, so they start at
    // the single check.
    private func status(_ message: ChatMessage) -> TimelineMessage.Status? {
        guard message.isOutgoing else { return nil }
        if message.returnedRevision != nil { return .failed }
        let transport = message.transportState ?? .serverAccepted
        guard transport == .serverAccepted else { return TimelineMessage.Status(rawValue: transport.rawValue) }
        switch (results?.page.receipts ?? source.messageReceipts)[message.id] {
        case .displayed?: return .displayed
        case .delivered?: return .delivered
        default: return .serverAccepted
        }
    }

    private func reactionUnavailableReason(_ message: ChatMessage) -> String? {
        guard !source.canReact(to: message) else { return nil }
        if source.isDemo { return "Sample messages can't be reacted to" }
        if message.encryptionProfile == "pending" { return "This message hasn’t been sent yet" }
        guard message.encryptionProfile == "modern" || message.encryptionProfile == "legacy" else { return "This message isn't encrypted" }
        if isGroup { return source.canSend(to: chatID) ? "This message has no group identity yet" : "Join the group to react" }
        guard let overview = source.encryptionOverview else { return "Checking \(title)'s encryption version…" }
        if overview.profile == .modern, !message.wireIDAuthenticated { return "This message has no authenticated identity" }
        return message.wireID == nil ? "This message has no identity to react to" : "Reactions aren't available for this message"
    }

    // Search results and starred messages leave others out, so a message among them proves nothing read up to it, and the
    // unread divider has no place among them.
    var showsWholeChat: Bool { results == nil }

    var firstUnreadID: String? { showsWholeChat ? source.openUnread.firstID : nil }

    var holdsNewest: Bool { showsWholeChat && source.openUnread.holdsNewest }

    // Changes with every message read: read it only in the view that shows it.
    var unreadCount: Int { source.openUnread.count }
}

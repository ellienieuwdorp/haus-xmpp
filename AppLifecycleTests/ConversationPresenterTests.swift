import ImageIO
import MessageStore
import OMEMO
import UIKit
import XCTest
@testable import HausXMPP

@MainActor
final class ConversationPresenterTests: XCTestCase {
    private static let account = "me@example.org"
    private static let peer = "alex@example.org"
    private static let room = "room@groups.example.org"

    private final class Source: ConversationSource {
        var accountID = ConversationPresenterTests.account
        var isDemo = false
        var messages: [ChatMessage] = []
        var messagesLoadedFor: String? = ConversationPresenterTests.peer
        var messageReactions: [String: [AuthenticatedReaction]] = [:]
        var messageReceipts: [String: MessageEventKind] = [:]
        var attachmentFiles: [String: URL] = [:]
        var attachmentDownloads: [String: AttachmentDownloadState] = [:]
        var linkPreviews: [String: FetchedLinkPreview] = [:]
        var linkPreviewUploadHosts: Set<String> = []
        var encryptionOverview: EncryptionOverview?
        var openChatTyping: [String]?
        let openUnread = OpenChatUnread()
        var groups: Set<String> = []
        var reactable = false
        func isGroup(_ chatID: String) -> Bool { groups.contains(chatID) }
        var peerNames = PeerNames()
        func names(in room: String, including people: [String]) -> [String: String] { peerNames.names(in: room, including: people) }
        func canSend(to chatID: String) -> Bool { true }
        func canReact(to message: StoredMessage) -> Bool { reactable }
        var revisable: Set<String> = []
        func canRevise(_ message: StoredMessage) -> Bool { revisable.contains(message.id) }
        func isBackfilling(chat: String) -> Bool { false }
        var blocked: Set<String> = []
        func isBlocked(_ chatID: String) -> Bool { blocked.contains(chatID) }
        var held = 0
        func heldMessages(in chatID: String) -> Int { held }
        func linkPreviewDisplayed(_ messageID: String) {}
        // The rule itself is `LinkPreviewPolicyTests`'.
        var fetchedFor: Set<String> = [ConversationPresenterTests.peer]
        func mayFetchLinkPreview(for message: StoredMessage) -> Bool { fetchedFor.contains(message.senderID) }
    }

    private let source = Source()

    private func presenter(chatID: String = peer, search: String = "", starred: Bool = false, searching: Bool = false) -> ConversationPresenter {
        ConversationPresenter(source: source, chatID: chatID, title: "Alex", searchTerm: search, starredOnly: starred, showingSearch: searching)
    }

    private func message(_ id: String, from sender: String = peer, chat: String = peer, body: String = "Hi", transport: OutgoingTransportState? = nil,
                         reply: MessageReply? = nil, unreadable: UnreadableReason? = nil, retracted: Bool = false, wire: String? = nil) -> ChatMessage {
        var message = StoredMessage(id: id, accountID: Self.account, chatID: chat, senderID: sender, body: body,
                                    isOutgoing: sender == Self.account, transportState: transport, reply: reply, encryptionProfile: "modern", wireID: wire,
                                    unreadableReason: unreadable)
        message.isRetracted = retracted
        return message
    }

    private func shown(_ id: String, in presenter: ConversationPresenter? = nil) throws -> TimelineMessage {
        try XCTUnwrap((presenter ?? self.presenter()).timelineMessages.first { $0.id == id }, id)
    }

    // A socket write is not delivery: receipts count only once the server accepted the message, and an own message with
    // no outbox row (archive, carbon) is already held by the server.
    func testASentMessageClaimsDeliveryOnlyAfterTheServerAcceptedIt() throws {
        let cases: [(transport: OutgoingTransportState?, receipt: MessageEventKind?, status: TimelineMessage.Status, line: UInt)] = [
            (.queued, .delivered, .queued, #line),
            (.submitting, .displayed, .submitting, #line),
            (.unconfirmed, .delivered, .unconfirmed, #line),
            (.failed, nil, .failed, #line),
            (.serverAccepted, nil, .serverAccepted, #line),
            (nil, nil, .serverAccepted, #line),
            (.serverAccepted, .delivered, .delivered, #line),
            (nil, .displayed, .displayed, #line),
        ]
        for (index, entry) in cases.enumerated() {
            let id = "own\(index)"
            source.messages = [message(id, from: Self.account, transport: entry.transport)]
            source.messageReceipts = entry.receipt.map { [id: $0] } ?? [:]
            XCTAssertEqual(try shown(id).status, entry.status, line: entry.line)
        }
        source.messages = [message("in")]
        source.messageReceipts = ["in": .displayed]
        XCTAssertNil(try shown("in").status, "a received message shows no status")
    }

    // Quick choices in menu order first, others after them by emoji. An unsent message keeps none.
    func testReactionsSummariseEveryActorInMenuOrder() throws {
        source.reactable = true
        source.messages = [message("m"), message("gone", retracted: true)]
        func reaction(_ actor: String, _ emoji: [String], on id: String) -> AuthenticatedReaction {
            AuthenticatedReaction(id: "\(actor)-\(id)", chatID: Self.peer, actorID: actor, targetWireID: id, reactions: emoji, updatedAt: .now)
        }
        source.messageReactions = [
            "m": [reaction(Self.peer, ["🎉", "👍", "❤️"], on: "m"), reaction(Self.account, ["👍", "🔥"], on: "m"), reaction("sam@example.org", ["👍"], on: "m")],
            "gone": [reaction(Self.peer, ["❤️"], on: "gone")],
        ]
        XCTAssertEqual(try shown("m").reactions, [
            TimelineReaction(emoji: "❤️", count: 1, isSelected: false),
            TimelineReaction(emoji: "👍", count: 3, isSelected: true),
            TimelineReaction(emoji: "🎉", count: 1, isSelected: false),
            TimelineReaction(emoji: "🔥", count: 1, isSelected: true),
        ])
        XCTAssertTrue(try shown("m").canReact)
        XCTAssertEqual(try shown("gone").reactions, [])
        XCTAssertFalse(try shown("gone").canReact)
    }

    // A quote shows its snapshot unless the quoted message was unsent; a quoted photo keeps its still's slot from the
    // snapshot's media type before the photo loads.
    func testQuotesFollowTheQuotedMessage() throws {
        source.messages = [
            message("unsent", body: "", retracted: true, wire: "wire"),
            message("text", from: Self.account, reply: MessageReply(messageID: "unsent", senderID: Self.peer, body: "See you at ten")),
            message("photo", reply: MessageReply(messageID: "elsewhere", senderID: Self.account, body: "Photo", mediaType: "image/jpeg")),
            message("alone", reply: MessageReply(messageID: "missing", senderID: Self.peer, body: "", wireID: "missing")),
        ]
        XCTAssertNil(try shown("alone").reply, "a reference whose original is not stored has no words to show")
        let text = try XCTUnwrap(try shown("text").reply)
        XCTAssertEqual(text.author, "Alex")
        XCTAssertEqual(text.body, "Message unsent")
        XCTAssertNil(text.thumbnail)
        let photo = try XCTUnwrap(try shown("photo").reply)
        XCTAssertEqual(photo.author, "You")
        XCTAssertEqual(photo.thumbnail?.mediaType, "image/jpeg")
        XCTAssertNil(photo.thumbnail?.localURL, "not loaded, so nothing to show in the slot yet")
        source.messages.append(message("received", reply: MessageReply(messageID: "wire", senderID: Self.peer, body: "See you at ten")))
        XCTAssertEqual(try shown("received").reply?.body, "Message unsent", "a received reply names the wire ID")
    }

    // A reply without a reference carries its quotation in the body: the bubble shows it as a quote of the loaded
    // message with the same author and words, and as an unlinked quote when none matches.
    func testABodyQuotationShowsAsAQuote() throws {
        let quotation = ReplyQuotation.text(author: Self.peer, quoting: "See you\nat ten")
        source.messages = [
            message("source", body: "See you\nat ten"),
            message("linked", from: Self.account, body: quotation + "Ten it is"),
            message("unlinked", body: ReplyQuotation.text(author: Self.account, quoting: "Never said") + "Sure"),
            message("stranger", body: ReplyQuotation.text(author: "sam@example.org", quoting: "See you\nat ten") + "Hi"),
            message("bare", body: quotation),
            message("kept", from: Self.account, body: "Ten it is",
                    reply: MessageReply(messageID: "source", senderID: Self.peer, body: "See you\nat ten")),
        ]
        let linked = try shown("linked")
        XCTAssertEqual(linked.body, "Ten it is")
        XCTAssertEqual(linked.reply, TimelineReply(author: "Alex", body: "See you\nat ten", messageID: "source"))
        let unlinked = try shown("unlinked")
        XCTAssertEqual(unlinked.body, "Sure")
        XCTAssertEqual(unlinked.reply, TimelineReply(author: "You", body: "Never said"))
        // In a direct chat a third author would show as the peer, so the text stays as written.
        XCTAssertNil(try shown("stranger").reply)
        XCTAssertNil(try shown("bare").reply, "a quotation with nothing after it is not a reply")
        XCTAssertEqual(try shown("bare").body, quotation)
        XCTAssertEqual(try shown("kept").reply?.messageID, "source")
    }

    func testAQuoteOfOneOfSeveralFilesNamesNoneOfThem() throws {
        let files = ["one", "two"].map { id in
            var file = message(id, body: "")
            file.attachment = StoredAttachment(name: id + ".jpg", mediaType: "image/jpeg", size: 1, hash: "", secret: Data([0]))
            return file
        }
        let answer = message("answer", from: Self.account, body: ReplyQuotation.text(author: Self.peer, quoting: files[0].quoteText) + "Nice")
        source.messages = [files[0], answer]
        XCTAssertEqual(try shown("answer").reply?.messageID, "one")
        source.messages = files + [answer]
        XCTAssertEqual(try shown("answer").reply, TimelineReply(author: "Alex", body: files[0].quoteText))
    }

    // A plain quote names no author, so it takes the author of the message whose words it copied, if one is loaded.
    func testAConversationsQuoteShowsAsAQuoteOfTheMessageItCopied() throws {
        let ours = ReplyQuotation.text(author: Self.peer, quoting: "Saturday?") + "Forgot the thing"
        source.messages = [
            message("link", from: Self.account, body: "Watch this\nhttps://video.example/v"),
            message("old", from: Self.account, body: ours),
            message("sent", from: Self.account, body: "Sure", reply: MessageReply(messageID: "x", senderID: Self.peer, body: "Lunch?")),
            message("copied", body: "> Watch this\n> https://video.example/v\nWill listen"),
            message("nested", body: ">> \(Self.peer)\n>> Saturday?\n> \n> Forgot the thing\nMe too"),
            message("toSent", body: ">> \(Self.peer)\n>> Lunch?\n>\n> Sure\nGreat"),
            message("selection", body: "> this\nYes"),
            message("face", body: ">_< oops\nfine"),
        ]
        let copied = try shown("copied")
        XCTAssertEqual(copied.body, "Will listen")
        XCTAssertEqual(copied.reply, TimelineReply(author: "You", body: "Watch this\nhttps://video.example/v", messageID: "link"))
        XCTAssertEqual(try shown("nested").reply, TimelineReply(author: "You", body: "Forgot the thing", messageID: "old"))
        XCTAssertEqual(try shown("toSent").reply?.messageID, "sent")
        XCTAssertEqual(try shown("selection").reply, TimelineReply(author: "", body: "this"), "no loaded message has those words")
        XCTAssertNil(try shown("face").reply)
        XCTAssertEqual(ConversationPresenter.shownBody(of: message("p", body: "> Hi\nHello"), accountID: Self.account, isGroup: false), "Hello")
    }

    // Report also blocks the sender, so a blocked sender or a room message offers none.
    func testOnlyAReceivedDirectMessageCanBeReported() throws {
        let room = "team@rooms.example.org"
        source.groups = [room]
        source.messages = [message("in"), message("out", from: Self.account), message("unsent", retracted: true),
                           message("member", from: "sam@example.org", chat: room)]
        XCTAssertTrue(try shown("in").canReport)
        XCTAssertFalse(try shown("out").canReport)
        XCTAssertFalse(try shown("unsent").canReport)
        XCTAssertFalse(try shown("member", in: presenter(chatID: room)).canReport)
        source.blocked = [Self.peer]
        XCTAssertFalse(try shown("in").canReport)
    }

    // Carried preview while its link is still in the body, else our fetch for the first previewable link, else a
    // request. Never on a file, an unsent or an unreadable message; the host is always the body link's.
    func testACardShowsTheCarriedPreviewElseOurFetchForTheFirstLink() throws {
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 300), format: { let format = UIGraphicsImageRendererFormat(); format.scale = 1; return format }())
            .pngData { $0.fill(CGRect(x: 0, y: 0, width: 600, height: 300)) }
        let fetchedImage = URL(fileURLWithPath: "/tmp/link-previews/news.jpg")
        source.linkPreviews = ["https://news.example/b": FetchedLinkPreview(title: "Fetched", summary: "From the page", imageFile: fetchedImage,
                                                                            imageWidth: 1200, imageHeight: 630)]
        var carried = message("carried", body: "see example.org/a and https://news.example/b")
        carried.linkPreview = StoredLinkPreview(url: "https://example.org/a", title: "Carried", summary: "From the sender", imageData: wide,
                                                imageType: "image/png", imageAlt: "A bridge", source: .sender)
        var corrected = message("corrected", body: "now https://News.example/b instead")
        corrected.linkPreview = StoredLinkPreview(url: "https://gone.example/", title: "Gone", source: .sender)
        var file = message("file", body: "https://news.example/b")
        file.attachment = StoredAttachment(name: "photo.jpg", mediaType: "image/jpeg", size: 1, hash: "", secret: Data())
        source.messages = [carried, corrected, message("waiting", body: "https://other.example/c"), message("plain", body: "No links here"), file,
                           message("unsent", body: "https://news.example/b", retracted: true)]

        let cards = presenter().timelineMessages
        func shown(_ id: String) throws -> TimelineMessage { try XCTUnwrap(cards.first { $0.id == id }, id) }
        let first = try XCTUnwrap(try shown("carried").linkPreview)
        XCTAssertEqual(first, TimelineLinkPreview(url: URL(string: "https://example.org/a")!, host: "example.org", title: "Carried", summary: "From the sender",
                                                  image: .data(wide), imageAlt: "A bridge", variant: .large, imageAspectRatio: 2))
        XCTAssertFalse(try shown("carried").wantsLinkPreview)

        // The cache is keyed by the normalised link; the card keeps the link as the body writes it.
        let fetched = try XCTUnwrap(try shown("corrected").linkPreview)
        XCTAssertEqual(fetched.url.absoluteString, "https://News.example/b")
        XCTAssertEqual(fetched.host, "news.example")
        XCTAssertEqual(fetched.title, "Fetched")
        XCTAssertEqual(fetched.image, .file(fetchedImage))
        XCTAssertEqual(fetched.variant, .large)
        XCTAssertEqual(try XCTUnwrap(fetched.imageAspectRatio), 1200.0 / 630, accuracy: 0.001)

        XCTAssertNil(try shown("waiting").linkPreview)
        XCTAssertTrue(try shown("waiting").wantsLinkPreview, "no card yet: the bubble asks for one when shown")
        for id in ["plain", "file", "unsent"] {
            XCTAssertNil(try shown(id).linkPreview, id)
            XCTAssertFalse(try shown(id).wantsLinkPreview, id)
        }
    }

    // A link another message fetched stays bare on our own message (the peer got nothing with it) and on a sender we
    // never fetch for.
    func testOurFetchShowsOnlyWhereWeWouldFetch() throws {
        source.linkPreviews = ["https://news.example/b": FetchedLinkPreview(title: "Fetched", summary: nil)]
        source.groups = [Self.room]
        source.messages = [message("contact", body: "https://news.example/b"),
                           message("own", from: Self.account, body: "https://news.example/b", transport: .serverAccepted),
                           message("stranger", from: "\(Self.room)/sam", chat: Self.room, body: "https://news.example/b")]

        XCTAssertEqual(try shown("contact").linkPreview?.title, "Fetched")
        for shown in [try shown("own"), try shown("stranger", in: presenter(chatID: Self.room))] {
            XCTAssertNil(shown.linkPreview, shown.id)
            XCTAssertFalse(shown.wantsLinkPreview, shown.id)
        }
    }

    // The chat's list of links gives a message of its own, not one in the loaded window, and shows every link in it. A
    // further link shows our fetch when another message led to one, but causes none.
    func testEachLinkOfAListedMessageShowsItsOwnPreviewAndOnlyTheFirstIsFetched() throws {
        let first = try XCTUnwrap(URL(string: "https://example.org/a")), second = try XCTUnwrap(URL(string: "https://news.example/b"))
        source.linkPreviews = [second.absoluteString: FetchedLinkPreview(title: "Fetched", summary: nil)]
        func titles(_ message: StoredMessage) -> [String?] { [first, second].map { source.linkPreview(for: $0, in: message)?.title } }
        let body = "> me\n> old https://quoted.example/x\nsee example.org/a and \(second)"

        let bare = message("bare", body: body)
        XCTAssertEqual(titles(bare), [nil, "Fetched"])
        XCTAssertEqual(source.linkPreviewToFetch(for: bare), first)
        source.linkPreviewUploadHosts = ["example.org"]
        XCTAssertEqual(source.linkPreviewToFetch(for: bare), second)
        source.linkPreviewUploadHosts = []

        var carried = bare
        carried.linkPreview = StoredLinkPreview(url: second.absoluteString, title: "Carried", source: .sender)
        XCTAssertEqual(titles(carried), [nil, "Carried"])
        XCTAssertNil(source.linkPreviewToFetch(for: carried), "the timeline shows the carried preview and fetches nothing")

        let own = message("own", from: Self.account, body: body, transport: .serverAccepted)
        let stranger = message("stranger", from: "stranger@example.org", body: body)
        for message in [own, stranger] {
            XCTAssertEqual(titles(message), [nil, nil], message.id)
            XCTAssertNil(source.linkPreviewToFetch(for: message), message.id)
        }

        XCTAssertNil(source.linkPreviewToFetch(for: message("http", body: "http://example.org/a")))
        source.accountID = "other@example.org"
        XCTAssertEqual(titles(carried), [nil, nil], "another account's message shows nothing")
        XCTAssertNil(source.linkPreviewToFetch(for: bare))
    }

    // A few kilobytes can declare a canvas that takes hundreds of megabytes to inflate, so the header is judged before
    // decoding. A correction keeps the message ID, so an image swapped for one of the same byte count is read afresh.
    func testACarriedImageDeclaringAHugeCanvasLeavesATextCard() throws {
        // Two valid blank 1-bit PNGs padded to the same length: 600 x 300 px, and 5,000 x 5,000 px (25 MP) in a few KB.
        var honest = Self.blankPNG(width: 600, height: 300)
        var huge = Self.blankPNG(width: 5_000, height: 5_000)
        let length = max(honest.count, huge.count) + 64
        honest = Self.padded(honest, to: length)
        huge = Self.padded(huge, to: length)
        XCTAssertEqual(honest.count, huge.count)
        XCTAssertLessThan(huge.count, 64 * 1024, "within the wire's embedded image limit")
        let claimed = try XCTUnwrap(CGImageSourceCreateWithData(huge as CFData, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any])
        XCTAssertEqual(claimed[kCGImagePropertyPixelWidth] as? Int, 5_000, "ImageIO reads the claimed canvas")

        var sent = message("m", body: "see https://example.org/a")
        sent.linkPreview = StoredLinkPreview(url: "https://example.org/a", title: "Bridge", imageData: honest, imageType: "image/png", source: .sender)
        source.messages = [sent]
        XCTAssertEqual(try shown("m").linkPreview?.variant, .large)
        XCTAssertEqual(try shown("m").linkPreview?.imageAspectRatio, 2)

        sent.linkPreview?.imageData = huge
        source.messages = [sent]
        let card = try XCTUnwrap(try shown("m").linkPreview)
        XCTAssertNil(card.image)
        XCTAssertEqual(card.variant, .text)
        XCTAssertNil(card.imageAspectRatio)
        XCTAssertEqual(card.title, "Bridge")
    }

    // Written by hand: drawing a canvas this size to encode it would take the memory the test is about.
    private static func blankPNG(width: UInt32, height: UInt32) -> Data {
        let row = 1 + (Int(width) + 7) / 8
        let raw = Data(count: row * Int(height))
        // zlib around raw deflate: header, data, Adler-32 of the zero bytes (a stays 1, b counts them).
        var zlib = Data([0x78, 0x9C])
        zlib.append(try! (raw as NSData).compressed(using: .zlib) as Data)
        zlib.append(contentsOf: bigEndian(UInt32(raw.count % 65_521) << 16 | 1))
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png.append(chunk("IHDR", bigEndian(width) + bigEndian(height) + [1, 0, 0, 0, 0]))
        png.append(chunk("IDAT", [UInt8](zlib)))
        png.append(chunk("IEND", []))
        return png
    }

    private static func padded(_ png: Data, to length: Int) -> Data {
        let filler = [UInt8]("Comment".utf8) + [0] + [UInt8](repeating: 0x20, count: length - png.count - 20)
        return png.prefix(33) + chunk("tEXt", filler) + png.dropFirst(33)
    }

    private static func chunk(_ type: String, _ body: [UInt8]) -> Data {
        let typed = [UInt8](type.utf8) + body
        return Data(bigEndian(UInt32(body.count)) + typed + bigEndian(crc32(typed)))
    }

    private static func bigEndian(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }

    private static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }

    func testVoiceOverNamesTheContactInADirectChatAndTheAuthorInAGroup() {
        func openings(_ presenter: ConversationPresenter) -> [String] {
            presenter.timelineMessagesNamingContact.map { String($0.accessibilityDescription.prefix { $0 != ":" && $0 != "," }) }
        }
        source.messages = [message("received"), message("unreadable", body: "", unreadable: .decryptFailed), message("own", from: Self.account)]
        XCTAssertEqual(openings(presenter()), ["Alex", "Alex", "You"])
        source.groups = [Self.room]
        source.messages = [message("group", from: "maya@example.org", chat: Self.room)]
        XCTAssertEqual(openings(presenter(chatID: Self.room)), ["maya"])
        source.peerNames.contacts = ["maya@example.org": "Maya Berg"]
        XCTAssertEqual(openings(presenter(chatID: Self.room)), ["Maya Berg"])
    }

    func testTypingShowsAtTheEndOfTheWholeChatOnly() {
        source.openChatTyping = [Self.peer]
        XCTAssertEqual(presenter().typing, TimelineTyping(author: nil, colorKey: Self.peer, accessibilityLabel: "Alex is typing…"))
        XCTAssertNil(presenter(searching: true).typing, "search lists a slice of history")
        XCTAssertNil(presenter(starred: true).typing)
        source.openChatTyping = nil
        XCTAssertNil(presenter().typing)

        let room = Self.room
        source.groups = [room]
        source.openChatTyping = ["maya@example.org", "sam@example.org"]
        XCTAssertEqual(presenter(chatID: room).typing,
                       TimelineTyping(author: "maya, sam", colorKey: "maya@example.org", accessibilityLabel: "maya and sam are typing…"))
    }

    // A slice of history leaves messages out, so it has no divider and what it shows reads nothing.
    func testSearchAndTheStarredFilterShowNoUnreadDividerAndReadNothing() {
        source.openUnread.opened(firstUnread: "first", count: 2)
        XCTAssertEqual(presenter().firstUnreadID, "first")
        XCTAssertTrue(presenter(searching: true).showsWholeChat, "an empty search hides nothing")
        for filtered in [presenter(search: "ten", searching: true), presenter(starred: true)] {
            XCTAssertNil(filtered.firstUnreadID)
            XCTAssertFalse(filtered.showsWholeChat)
        }
    }
}

extension ConversationPresenterTests {
    // Skips a file with no caption and a message that can no longer be revised.
    func testUpArrowEditsTheNewestMessageThatOffersEdit() {
        source.messages = [message("older", from: Self.account, body: "First"), message("photo", from: Self.account, body: ""),
                           message("received"), message("locked", from: Self.account, body: "Too late")]
        XCTAssertNil(presenter().newestEditable)
        source.revisable = ["older", "photo"]
        XCTAssertEqual(presenter().newestEditable?.id, "older")
        source.revisable.insert("locked")
        XCTAssertEqual(presenter().newestEditable?.id, "locked")
    }

    func testOnlyALoadedEmptyChatSaysSo() {
        func notice(loadedFor: String?, search: String = "", starred: Bool = false) -> String? {
            ConversationPresenter.emptyNotice(isEmpty: true, loadedFor: loadedFor, chatID: "alex", searchTerm: search, starredOnly: starred)?.title
        }
        XCTAssertNil(notice(loadedFor: nil), "the first page is still loading")
        XCTAssertNil(notice(loadedFor: "maya"), "the loaded page is the previous chat's")
        XCTAssertEqual(notice(loadedFor: "alex"), "No messages yet")
        XCTAssertEqual(notice(loadedFor: "alex", search: "ten", starred: true), "No matching messages")
        XCTAssertNil(notice(loadedFor: nil, search: "ten"), "a search waits for the load too")

        // The filters decide emptiness: a chat with messages, none of them starred or matching.
        source.messages = [message("m", body: "Ten it is")]
        XCTAssertNil(presenter().emptyNotice)
        XCTAssertEqual(presenter(starred: true).emptyNotice?.title, "No starred messages")
        XCTAssertEqual(presenter(search: "eleven").emptyNotice?.title, "No matching messages")
        XCTAssertNil(presenter(search: "ten").emptyNotice, "search ignores case")
    }

    func testAMessageStillWaitingToBeSentIsNotCalledUnencrypted() throws {
        source.messages = [("pending", "waiting"), (nil, "plain")].map { profile, id in
            StoredMessage(id: id, accountID: Self.account, chatID: Self.peer, senderID: Self.account, body: "Hi", isOutgoing: true, encryptionProfile: profile)
        }
        XCTAssertEqual(try shown("waiting").reactionUnavailableReason, "This message hasn’t been sent yet")
        XCTAssertEqual(try shown("plain").reactionUnavailableReason, "This message isn't encrypted")
    }

    // A stranger's first message waits encrypted: the person did write, and nothing of it shows yet.
    func testAChatWithOnlyHeldMessagesSaysTheyWait() {
        source.held = 1
        XCTAssertEqual(presenter().emptyNotice?.title, "An encrypted message is waiting")
        source.held = 2
        XCTAssertEqual(presenter().emptyNotice?.title, "2 encrypted messages are waiting")
        XCTAssertEqual(presenter(starred: true).emptyNotice?.title, "No starred messages")
    }

    func testAnUnsentReplyQuotesNothing() throws {
        source.messages = [message("text", body: "", reply: MessageReply(messageID: "first", senderID: Self.peer, body: "See you at ten"), retracted: true)]
        XCTAssertNil(try shown("text").reply)
    }

    // The message was delivered; only its unsend was not.
    func testAReturnedUnsendFailsOnADeliveredMessage() throws {
        var own = message("own", from: Self.account, transport: .serverAccepted)
        own.returnedRevision = ReturnedRevision(body: nil, rejection: "remote-server-timeout")
        source.messages = [own]
        source.messageReceipts = ["own": .delivered]
        let shown = try shown("own")
        XCTAssertEqual(shown.status, .failed)
        XCTAssertEqual(shown.footerText.components(separatedBy: " · ").first, "Not unsent")
        XCTAssertTrue(shown.accessibilityDescription.contains("Not unsent: Their server didn't answer."))
    }
}

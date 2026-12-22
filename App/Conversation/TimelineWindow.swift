import Foundation
import MessageStore

// What a timeline lists and where it opens. A list with another `id` replaces the one on screen and is put at `place`;
// every other change keeps the reader's row.
struct TimelineListing: Equatable {
    enum Place: Equatable {
        // The unread divider, or the newest message without one.
        case opening
        case newest
        case message(String)
    }

    struct ID: Equatable {
        var isResults = false
        var serial = 0
    }

    var id = ID()
    var place = Place.opening
    // Messages after the last one listed exist, so the end of the list is not the newest message.
    var hasNewer = false
}

// The part of the open chat that is loaded, so a long history costs what a short one does. While the reader follows the
// newest message it is the newest `count`. Anywhere else it runs between two positions, so what arrives, or moves, takes
// no row from under the reader.
struct TimelineWindow {
    static let page = 100, newerPage = 200, capacity = 500
    static let around = 100

    enum Step: Equatable { case older, newer, newest, around(String) }

    struct Request: Sendable {
        fileprivate let opening: Int, serial: Int
        fileprivate let step: Step?
        fileprivate let count: Int, held: Int
        fileprivate let span: (from: ChatLibraryCursor, through: ChatLibraryCursor?)?
        fileprivate let isAtNewest: Bool, opensAtUnread: Bool
        fileprivate let reader: ChatLibraryCursor?

        func window(oldest: MessagePosition?, firstUnread: MessagePosition?) -> ChatWindow {
            switch step {
            case .newest: return .newest(limit: page)
            case .around(let id): return .around(messageID: id, older: around, limit: 2 * around)
            case .older: return within(minimum: held + page, dropping: .newest)
            case .newer: return within(newer: newerPage, dropping: .oldest)
            case nil: break
            }
            guard isAtNewest else { return within(minimum: count, dropping: .newest) }
            for boundary in [oldest, firstUnread].compactMap(\.self) where boundary.newerCount + OpenChatUnread.context < capacity {
                return .newest(limit: max(count, boundary.newerCount + 1 + OpenChatUnread.context))
            }
            guard opensAtUnread, let firstUnread else { return .newest(limit: count) }
            return .around(messageID: firstUnread.messageID, older: OpenChatUnread.context, limit: 2 * around)
        }

        private func within(minimum: Int = 0, newer: Int = 0, dropping: ChatSpan.End) -> ChatWindow {
            guard let span else { return .newest(limit: count) }
            return .span(ChatSpan(from: span.from, through: span.through, minimum: minimum, newer: newer, limit: capacity, dropping: dropping,
                                  reader: reader))
        }
    }

    private(set) var listing = TimelineListing()
    private(set) var hasOlder = false
    private(set) var newestReceivedID: String?
    // The unread boundary is after the last loaded message.
    private(set) var unreadIsAhead = false
    private(set) var step: Step?
    var followsNewest = true
    // The message the reader's place in the chat hangs on, asked for as a load starts.
    var reader: (@MainActor () -> String?)?

    // Changes with each opening, and `serial` with each step: a load from before either answers neither.
    private var opening = 0, serial = 0
    private var count = page, held = 0
    private var span: (from: ChatLibraryCursor, through: ChatLibraryCursor)?

    mutating func reopen() {
        let next = (listing.id.serial + 1, opening + 1, reader)
        self = TimelineWindow()
        (listing.id.serial, opening, reader) = next
    }

    mutating func go(_ step: Step) {
        serial += 1
        self.step = step
    }

    // A load that failed leaves nothing for a later one to move.
    mutating func abandon(_ step: Step) { if self.step == step { self.step = nil } }

    mutating func awaitOlder() { count = min(Self.capacity, max(count, held + Self.page)) }

    // The reader is taken to a message they send. One that would be past the end of the window needs it moved.
    mutating func messageSent() {
        if listing.hasNewer || held >= Self.capacity && !followsNewest { go(.newest) }
    }

    func request(opensAtUnread: Bool, reader: ChatLibraryCursor? = nil) -> Request {
        Request(opening: opening, serial: serial, step: step, count: count, held: held,
                span: span.map { ($0.from, listing.hasNewer ? $0.through : nil) },
                isAtNewest: span == nil || followsNewest && !listing.hasNewer, opensAtUnread: opensAtUnread, reader: reader)
    }

    func isCurrent(_ request: Request) -> Bool { request.opening == opening }

    mutating func took(_ page: TimelinePage, for request: Request? = nil) {
        if let request, request.serial == serial { step = nil }
        let messages = page.messages, wasLoaded = span != nil
        let jumped = if let last = span?.through, let first = messages.first { ChatLibraryCursor(first) > last } else { false }
        held = messages.count
        span = if let first = messages.first, let last = messages.last { (ChatLibraryCursor(first), ChatLibraryCursor(last)) } else { nil }
        (hasOlder, listing.hasNewer, unreadIsAhead) = (page.hasOlder, page.hasNewer, page.unreadIsAhead)
        newestReceivedID = page.newestReceivedID
        switch request?.step {
        case .newest: replaced(at: .newest); count = Self.page
        case .around(let id): replaced(at: .message(id)); count = held
        case .older, .newer: count = max(Self.page, held)
        case nil:
            if wasLoaded, jumped { replaced(at: .opening) }
            count = min(Self.capacity, max(count, held))
        }
    }

    private mutating func replaced(at place: TimelineListing.Place) {
        listing.id.serial += 1
        listing.place = place
    }
}

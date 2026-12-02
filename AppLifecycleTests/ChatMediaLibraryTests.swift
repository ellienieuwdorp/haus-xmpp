import MessageStore
import XCTest
@testable import HausXMPP

@MainActor
final class ChatMediaLibraryTests: XCTestCase {
    private static let account = "me@example.org"
    private static let peer = "alex@example.org"

    // Each read parks until the test answers it, so changes can be made while it is in flight.
    private final class Source: ChatLibrarySource {
        var accountID = ChatMediaLibraryTests.account
        private(set) var requests: [(window: ChatLibraryWindow, limit: Int)] = []
        private var waiting: [CheckedContinuation<ChatLibraryPage, any Error>] = []

        func chatLibraryPage(accountID: String, chatID: String, kind: ChatLibraryKind, window: ChatLibraryWindow,
                             limit: Int) async throws -> ChatLibraryPage {
            requests.append((window, limit))
            return try await withCheckedThrowingContinuation { waiting.append($0) }
        }

        func answer(_ ids: [Int], older: Int? = nil, newer: Int? = nil) {
            let page = ChatLibraryPage(items: ids.map(ChatMediaLibraryTests.photo), older: older.map(ChatMediaLibraryTests.cursor),
                                       newer: newer.map(ChatMediaLibraryTests.cursor))
            waiting.removeFirst().resume(returning: page)
        }

        // Bounded: a read that never comes fails the count check instead of hanging.
        func requested(_ count: Int) async {
            for _ in 0..<1_000 where requests.count < count { await Task.yield() }
            XCTAssertEqual(requests.count, count)
        }
    }

    private static func photo(_ index: Int) -> StoredMessage {
        StoredMessage(id: "m\(index)", accountID: account, chatID: peer, senderID: peer, body: "", sentAt: Date(timeIntervalSince1970: 100),
                      attachment: StoredAttachment(name: "\(index).jpg", mediaType: "image/jpeg", size: 1, hash: "", secret: Data([1])))
    }

    private static func cursor(_ index: Int) -> ChatLibraryCursor { ChatLibraryCursor(photo(index)) }

    private let source = Source()

    private func library(pageSize: Int = 4) -> ChatMediaLibrary {
        ChatMediaLibrary(source: source, accountID: Self.account, chatID: Self.peer, kind: .media, pageSize: pageSize)
    }

    private func ids(_ library: ChatMediaLibrary) -> [String] { library.items.map(\.id) }

    func testAGalleryOpensAroundAMessageAndPagesBothWaysWithoutRepeats() async {
        let library = self.library()
        let opening = Task { await library.start(around: "m5") }
        await source.requested(1)
        XCTAssertEqual(source.requests[0].window, .around(messageID: "m5"))
        XCTAssertEqual(source.requests[0].limit, 2, "half a page on each side")
        source.answer([3, 4, 5, 6, 7], older: 3, newer: 7)
        await opening.value
        XCTAssertEqual(ids(library), ["m3", "m4", "m5", "m6", "m7"])
        XCTAssertTrue(library.hasOlder && library.hasNewer)

        // Asked twice while the first read runs: one read, after it.
        let older = Task { await library.loadOlder() }
        let again = Task { await library.loadOlder() }
        await source.requested(2)
        XCTAssertEqual(source.requests[1].window, .before(Self.cursor(3)))
        source.answer([1, 2, 3])
        await older.value
        await again.value
        XCTAssertEqual(source.requests.count, 2)
        XCTAssertEqual(ids(library), ["m1", "m2", "m3", "m4", "m5", "m6", "m7"])
        XCTAssertFalse(library.hasOlder)

        let newer = Task { await library.loadNewer() }
        await source.requested(3)
        XCTAssertEqual(source.requests[2].window, .after(Self.cursor(7)))
        source.answer([7, 8])
        await newer.value
        XCTAssertEqual(ids(library), ["m1", "m2", "m3", "m4", "m5", "m6", "m7", "m8"])
        XCTAssertFalse(library.hasNewer)
        XCTAssertEqual(library.index(of: "m5"), 4)
    }

    func testARefreshRereadsTheHeldWindowInPlace() async {
        let library = self.library()
        let opening = Task { await library.start() }
        await source.requested(1)
        XCTAssertEqual(source.requests[0].window, .newest)
        source.answer([5, 6], older: 5)
        await opening.value

        let refresh = Task { await library.refresh() }
        await source.requested(2)
        XCTAssertEqual(source.requests[1].window, .span(from: Self.cursor(5), through: nil))
        XCTAssertEqual(source.requests[1].limit, 6, "the held items and a page of new ones")
        source.answer([5, 7], older: 5)
        await refresh.value
        XCTAssertEqual(ids(library), ["m5", "m7"])
    }

    func testTheRegistryRefreshesOnlyThatChatsLibraries() async {
        let registry = ChatLibraryRegistry()
        let library = self.library()
        registry.add(library)
        let opening = Task { await library.start() }
        await source.requested(1)
        source.answer([1])
        await opening.value

        registry.chatChanged("maya@example.org", account: Self.account)
        registry.chatChanged(Self.peer, account: "other@example.org")
        registry.chatChanged(Self.peer, account: Self.account)
        await source.requested(2)
        XCTAssertEqual(source.requests[1].window, .span(from: nil, through: nil))
        source.answer([1, 2])
        for _ in 0..<1_000 where library.items.count < 2 { await Task.yield() }
        XCTAssertEqual(ids(library), ["m1", "m2"])
    }

    func testAnAccountSwitchMidReadDropsThePageAndEmptiesTheLibrary() async {
        let library = self.library()
        let opening = Task { await library.start() }
        await source.requested(1)
        source.answer([3, 4], older: 3)
        await opening.value

        let older = Task { await library.loadOlder() }
        await source.requested(2)
        source.accountID = "other@example.org"
        source.answer([1, 2])
        await older.value
        XCTAssertTrue(library.items.isEmpty)
        XCTAssertFalse(library.hasOlder || library.isLoading)
        await library.loadOlder()
        await library.refresh()
        XCTAssertEqual(source.requests.count, 2, "an emptied library reads nothing until it starts again")
        await library.start()
        XCTAssertEqual(source.requests.count, 2, "nor for another account")

        // The model empties a library the moment the account changes, before any read returns.
        source.accountID = Self.account
        let registry = ChatLibraryRegistry()
        let other = self.library()
        registry.add(other)
        let reading = Task { await other.start() }
        await source.requested(3)
        registry.accountChanged(to: "other@example.org")
        XCTAssertTrue(other.items.isEmpty && !other.isLoading)
        source.answer([9])
        await reading.value
        XCTAssertTrue(other.items.isEmpty, "the earlier account's page never shows")
    }

    func testARestartDropsTheReadItReplaced() async {
        let library = self.library()
        let first = Task { await library.start(around: "m5") }
        await source.requested(1)
        let second = Task { await library.start() }
        await source.requested(2)
        source.answer([4, 5, 6])
        await first.value
        XCTAssertTrue(library.items.isEmpty && library.isLoading)
        source.answer([8, 9])
        await second.value
        XCTAssertEqual(ids(library), ["m8", "m9"])
        XCTAssertFalse(library.isLoading || library.failed)
    }
}

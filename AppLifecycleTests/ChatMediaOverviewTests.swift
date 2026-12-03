import MessageStore
import SwiftUI
import XCTest
@testable import HausXMPP

@MainActor
final class ChatMediaOverviewTests: XCTestCase {
    private static let locale = Locale(identifier: "en_US")
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Amsterdam") ?? .gmt
        return calendar
    }()

    private static func date(_ iso: String) -> Date { (try? Date(iso, strategy: .iso8601)) ?? .distantPast }

    func testMonthsComeNewestFirstAndSplitAtLocalMidnight() {
        // Oldest first, as a library holds them. Amsterdam is UTC+1 in winter.
        let items = [
            ("a", Self.date("2026-10-31T22:30:00Z")), // 31 October, 23:30
            ("b", Self.date("2026-10-31T23:10:00Z")), // 1 November, 00:10
            ("c", Self.date("2026-11-30T22:59:00Z")), // 30 November, 23:59
            ("d", Self.date("2026-11-30T23:30:00Z")), // 1 December, 00:30
        ]
        let months = ChatMediaFormat.months(items, date: \.1, calendar: Self.calendar, locale: Self.locale)
        XCTAssertEqual(months.map(\.title), ["December 2026", "November 2026", "October 2026"])
        XCTAssertEqual(months.map { $0.items.map(\.0) }, [["d"], ["c", "b"], ["a"]])
        XCTAssertTrue(ChatMediaFormat.months([(String, Date)](), date: \.1, calendar: Self.calendar, locale: Self.locale).isEmpty)
    }

    func testDocumentDetailLeavesOutAnUnknownSize() {
        let date = Self.date("2026-11-30T23:30:00Z")
        XCTAssertNil(ChatMediaFormat.size(0), "legacy media can arrive without a size")
        XCTAssertEqual(ChatMediaFormat.documentDetail(size: 0, sender: "Alex", date: date, calendar: Self.calendar, locale: Self.locale),
                       "Alex · Dec 1, 2026")
        let sized = ChatMediaFormat.documentDetail(size: 2_500_000, sender: "You", date: date, calendar: Self.calendar, locale: Self.locale)
        XCTAssertEqual(sized, "\(ChatMediaFormat.size(2_500_000) ?? "") · You · Dec 1, 2026")
    }

    func testSendersReadAsTheChatShowsThem() {
        XCTAssertEqual(ChatMediaFormat.sender("me@example.org", isOutgoing: true, isGroup: false, chatTitle: "Alex"), "You")
        XCTAssertEqual(ChatMediaFormat.sender("alex@example.org", isOutgoing: false, isGroup: false, chatTitle: "Alex"), "Alex")
        XCTAssertEqual(ChatMediaFormat.sender("trail@rooms.example.org/Maya", isOutgoing: false, isGroup: true, chatTitle: "Trail crew"), "Maya")
        XCTAssertEqual(ChatMediaFormat.sender("trail@rooms.example.org", isOutgoing: false, isGroup: true, chatTitle: "Trail crew"), "trail")
    }

    func testGridItemsReadAsKindLengthSenderAndDay() {
        let day = ChatMediaFormat.day(Self.date("2026-11-30T23:30:00Z"), calendar: Self.calendar, locale: Self.locale, style: .long)
        XCTAssertEqual(day, "December 1, 2026")
        XCTAssertEqual(ChatMediaFormat.mediaLabel(isVideo: false, seconds: nil, sender: "Alex", day: day),
                       "Photo, from Alex, December 1, 2026")
        XCTAssertEqual(ChatMediaFormat.mediaLabel(isVideo: true, seconds: 7.6, sender: "You", day: day),
                       "Video, \(MediaDuration.spokenLabel(7.6)), from You, December 1, 2026")
        XCTAssertEqual(ChatMediaFormat.mediaLabel(isVideo: true, seconds: nil, sender: "Alex", day: day),
                       "Video, from Alex, December 1, 2026", "a video not yet downloaded has no known length")
    }

    func testLinksShowTheirPreviewOverTheHostOrTheAddressAlone() {
        let url = URL(string: "https://www.example.org/ferry/timetable")!
        func lines(_ title: String?, _ summary: String? = nil) -> [String?] {
            let preview = TimelineLinkPreview(url: url, host: "example.org", title: title, summary: summary, variant: .text)
            let lines = ChatMediaFormat.linkLines(url, preview: preview)
            return [lines.title, lines.summary, lines.host]
        }
        XCTAssertEqual(lines("Ferry timetable", "Every half hour\n"), ["Ferry timetable", "Every half hour", "example.org"])
        XCTAssertEqual(lines("Ferry timetable", " "), ["Ferry timetable", nil, "example.org"])
        XCTAssertEqual(lines("  "), [url.absoluteString, nil, nil], "the address names the host itself")
        let plain = ChatMediaFormat.linkLines(url, preview: nil)
        XCTAssertEqual([plain.title, plain.summary, plain.host], [url.absoluteString, nil, nil])
    }

    func testATapOpensADownloadedFileDownloadsAMissingOneAndWaitsForARunningOne() {
        let file = URL(fileURLWithPath: "/tmp/x.jpg")
        let received = StoredAttachment(name: "x.jpg", mediaType: "image/jpeg", size: 0, hash: "", secret: Data([1]), url: "https://example.org/x")
        var pending = received
        pending.uploadState = .pending
        var addressless = received
        addressless.url = nil

        XCTAssertEqual(ChatMediaAction.decide(localFile: file, attachment: received, download: .loading), .open(file))
        XCTAssertEqual(ChatMediaAction.decide(localFile: file, attachment: pending, download: nil), .open(file))
        XCTAssertEqual(ChatMediaAction.decide(localFile: nil, attachment: received, download: nil), .download)
        XCTAssertEqual(ChatMediaAction.decide(localFile: nil, attachment: received, download: .tapToDownload(.size)), .download)
        XCTAssertEqual(ChatMediaAction.decide(localFile: nil, attachment: received, download: .failed), .download)
        XCTAssertEqual(ChatMediaAction.decide(localFile: nil, attachment: received, download: .loading), .wait)
        XCTAssertEqual(ChatMediaAction.decide(localFile: nil, attachment: received, download: .tooLarge), .unavailable)
        XCTAssertEqual(ChatMediaAction.decide(localFile: nil, attachment: received, download: .mismatch), .unavailable)
        XCTAssertEqual(ChatMediaAction.decide(localFile: nil, attachment: pending, download: nil), .unavailable, "an own upload is not fetched back")
        XCTAssertEqual(ChatMediaAction.decide(localFile: nil, attachment: addressless, download: nil), .unavailable)
        XCTAssertEqual(ChatMediaAction.decide(localFile: nil, attachment: nil, download: nil), .unavailable)
    }

    // Two months of 5 and 2 items in rows of 3:
    //   0 1 2      5 6
    //   3 4
    func testArrowKeysFollowTheRowsOfEachMonth() {
        func step(_ index: Int?, _ move: ChatMediaGridFocus.Move) -> Int? {
            ChatMediaGridFocus.step(from: index, move, columns: 3, sections: [5, 2])
        }
        XCTAssertEqual(step(nil, .down), 0, "the first arrow focuses the newest item")
        XCTAssertEqual(step(0, .right), 1)
        XCTAssertEqual(step(2, .right), 3, "reading order wraps")
        XCTAssertNil(step(0, .left))
        XCTAssertNil(step(6, .right))
        XCTAssertEqual(step(1, .down), 4)
        XCTAssertEqual(step(2, .down), 4, "a short last row takes its last item")
        XCTAssertEqual(step(4, .down), 6, "into the next month, same column")
        XCTAssertEqual(step(3, .down), 5)
        XCTAssertNil(step(6, .down))
        XCTAssertEqual(step(4, .up), 1)
        XCTAssertEqual(step(6, .up), 4, "back to the month above, same column")
        XCTAssertEqual(step(5, .up), 3)
        XCTAssertNil(step(1, .up))
        XCTAssertNil(ChatMediaGridFocus.step(from: nil, .down, columns: 3, sections: []))
        XCTAssertEqual(ChatMediaGridFocus.step(from: 1, .down, columns: 3, sections: [2, 0, 1]), 2, "an empty month is skipped")
    }

    #if os(iOS)
    // Answers at once and always has an older page, so a progress row that counts as on screen keeps asking.
    private final class EndlessSource: ChatLibrarySource {
        var accountID = "me@example.org"
        private(set) var reads = 0

        func chatLibraryPage(accountID: String, chatID: String, kind: ChatLibraryKind, window: ChatLibraryWindow,
                             limit: Int) -> ChatLibraryPage {
            reads += 1
            let photo = StoredMessage(id: "m\(reads)", accountID: accountID, chatID: chatID, senderID: chatID, body: "",
                                      sentAt: Date(timeIntervalSince1970: 1_000 - Double(reads)),
                                      attachment: StoredAttachment(name: "a.jpg", mediaType: "image/jpeg", size: 1, hash: "", secret: Data([1])))
            return ChatLibraryPage(items: [photo], older: reads < 50 ? ChatLibraryCursor(photo) : nil, newer: nil)
        }
    }

    private struct Below<Row: View>: View {
        let lazy: Bool
        @ViewBuilder let row: Row

        var body: some View {
            if lazy {
                List { ForEach(0..<200, id: \.self) { Text(verbatim: "\($0)") }; row }
            } else {
                ScrollView { VStack(spacing: 0) { Color.clear.frame(height: 8_000); row } }
            }
        }
    }

    func testOlderPagesLoadOnlyOnceTheProgressRowIsScrolledIntoSight() async throws {
        for lazy in [false, true] {
            let source = EndlessSource()
            let library = ChatMediaLibrary(source: source, accountID: source.accountID, chatID: "alex@example.org", kind: .media)
            await library.start()
            let state = ChatMediaListState(library: library, started: true, tab: .media)
            let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
            window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
            window.rootViewController = UIHostingController(rootView: Below(lazy: lazy) { ChatMediaProgressRow(state: state) })
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            await frames(10)
            XCTAssertEqual(source.reads, 1, "out of sight, lazy \(lazy)")

            let scroll = try XCTUnwrap(Self.scrollView(in: window))
            for _ in 0..<100 where source.reads == 1 {
                scroll.contentOffset.y = scroll.contentSize.height - scroll.bounds.height
                await frames(1)
            }
            XCTAssertGreaterThan(source.reads, 1, "in sight, lazy \(lazy)")
        }
    }

    private func frames(_ count: Int) async {
        for _ in 0..<count {
            await withCheckedContinuation { done in
                CATransaction.begin()
                CATransaction.setCompletionBlock { DispatchQueue.main.async { done.resume() } }
                CATransaction.commit()
                CATransaction.flush()
            }
        }
    }

    private static func scrollView(in view: UIView) -> UIScrollView? {
        (view as? UIScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
    }
    #endif
}

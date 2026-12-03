import XCTest
@testable import HausXMPP

final class PinTipsTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    private func suite() throws -> UserDefaults {
        let suite = "haus.xmpp.tests.pinTips.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    // Day `n` of a fixed week, at `hour` UTC.
    private func day(_ number: Int, _ hour: Int = 12) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 - 1_800_000_000.truncatingRemainder(dividingBy: 86_400) + Double(number * 86_400 + hour * 3_600))
    }

    private func store(_ account: String, _ defaults: UserDefaults, clock: @escaping () -> Date) -> PinTipsStore {
        PinTipsStore(account: account, defaults: defaults, now: clock, calendar: calendar)
    }

    func testAChatOpenedOnThreeDifferentDaysOfAWeekIsSuggestedAtZeroPins() throws {
        let defaults = try suite()
        var now = day(0)
        let tips = store("alice@example.org", defaults) { now }
        tips.recordOpen("maya@example.org")
        now = day(0, 18)
        tips.recordOpen("maya@example.org")
        now = day(3)
        tips.recordOpen("maya@example.org")
        tips.recordOpen("alex@example.org")
        XCTAssertNil(tips.suggestion(pinCount: 0, unpinned: ["maya@example.org", "alex@example.org"]), "two days, however many opens")
        now = day(6)
        tips.recordOpen("maya@example.org")
        XCTAssertEqual(tips.suggestion(pinCount: 0, unpinned: ["maya@example.org", "alex@example.org"]), "maya@example.org")
        XCTAssertNil(tips.suggestion(pinCount: 1, unpinned: ["maya@example.org"]))
        XCTAssertNil(tips.suggestion(pinCount: 0, unpinned: ["alex@example.org"]), "only an unpinned chat")
        now = day(8)
        XCTAssertNil(tips.suggestion(pinCount: 0, unpinned: ["maya@example.org"]), "day 0 left the week")
    }

    func testNotNowIsFinal() throws {
        let defaults = try suite()
        var now = day(0)
        let tips = store("alice@example.org", defaults) { now }
        for number in 0..<3 {
            now = day(number)
            tips.recordOpen("maya@example.org")
        }
        XCTAssertEqual(tips.suggestion(pinCount: 0, unpinned: ["maya@example.org"]), "maya@example.org")
        tips.finishSuggestion()
        for number in 3..<6 {
            now = day(number)
            tips.recordOpen("alex@example.org")
        }
        XCTAssertNil(tips.suggestion(pinCount: 0, unpinned: ["maya@example.org", "alex@example.org"]))
        XCTAssertEqual(tips.record.opens, [:])
    }

    func testTheHoldTipComesOnceFromTheSecondPin() throws {
        let tips = store("alice@example.org", try suite()) { .distantPast }
        XCTAssertFalse(tips.showsHoldTip(pinCount: 1))
        XCTAssertTrue(tips.showsHoldTip(pinCount: 2))
        tips.finishHoldTip()
        XCTAssertFalse(tips.showsHoldTip(pinCount: 2))
        XCTAssertFalse(tips.showsHoldTip(pinCount: 5))
    }

    func testEachAccountHasItsOwnTips() throws {
        let defaults = try suite()
        var now = day(0)
        let alice = store("alice@example.org", defaults) { now }
        let bob = store("bob@example.org", defaults) { now }
        for number in 0..<3 {
            now = day(number)
            alice.recordOpen("maya@example.org")
            bob.recordOpen("maya@example.org")
        }
        alice.finishSuggestion()
        alice.finishHoldTip()
        XCTAssertNil(alice.suggestion(pinCount: 0, unpinned: ["maya@example.org"]))
        XCTAssertEqual(bob.suggestion(pinCount: 0, unpinned: ["maya@example.org"]), "maya@example.org")
        XCTAssertTrue(bob.showsHoldTip(pinCount: 2))
    }
}

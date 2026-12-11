import XCTest
@testable import HausXMPP

// What the bubbles read about uploads: only the selected account's, only forward, and nothing once an attempt ended.
@MainActor
final class UploadProgressTests: XCTestCase {
    private let alice = "alice@example.org", bob = "bob@example.org"

    func testAnUploadReachesItsBubbleOnlyForwardAndGoesWhenItEnds() {
        let progress = UploadProgress()
        progress.select(account: alice)
        let attempt = UploadTag(account: alice, messageID: "m1", url: "https://upload.example.org/a")
        progress.apply(.sent(attempt, fraction: 0.3))
        progress.apply(.sent(attempt, fraction: 0.2))
        XCTAssertEqual(progress.fractions, ["m1": 0.3], "a late report never moves the bar back")
        progress.apply(.ended(attempt))
        progress.apply(.sent(attempt, fraction: 0.9))
        XCTAssertEqual(progress.fractions, [:], "an attempt that ended shows nothing more")

        let retry = UploadTag(account: alice, messageID: "m1", url: "https://upload.example.org/b")
        progress.apply(.sent(retry, fraction: 0.1))
        XCTAssertEqual(progress.fractions, ["m1": 0.1], "a new attempt starts from its own beginning")
    }

    func testAnotherAccountsUploadNeverShowsAndSwitchingLeavesNothingBehind() {
        let progress = UploadProgress()
        progress.select(account: alice)
        progress.apply(.sent(UploadTag(account: bob, messageID: "b1", url: "u"), fraction: 0.5))
        XCTAssertEqual(progress.fractions, [:])
        let attempt = UploadTag(account: alice, messageID: "a1", url: "u")
        progress.apply(.sent(attempt, fraction: 0.5))
        XCTAssertEqual(progress.fractions, ["a1": 0.5])

        progress.select(account: bob)
        XCTAssertEqual(progress.fractions, [:], "switching accounts empties it")
        progress.apply(.sent(attempt, fraction: 0.6))
        progress.apply(.ended(attempt))
        XCTAssertEqual(progress.fractions, [:], "the previous account's upload, still running, shows nowhere")
    }

    func testVoiceOverHearsWholePercents() {
        XCTAssertEqual(UploadProgress.percent(0.807), "80%")
    }
}

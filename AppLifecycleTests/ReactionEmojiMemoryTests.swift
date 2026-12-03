import XCTest
@testable import HausXMPP

final class ReactionEmojiMemoryTests: XCTestCase {
    private var defaults = UserDefaults()
    private let suite = "ReactionEmojiMemoryTests"

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testRecentsAreNewestFirstWithoutRepeatsAndCapped() {
        ReactionEmojiMemory.record("😀", defaults)
        ReactionEmojiMemory.record("👍🏽", defaults)
        ReactionEmojiMemory.record("😀", defaults)
        XCTAssertEqual(ReactionEmojiMemory.recents(defaults), ["😀", "👍🏽"], "the toned form as chosen")
        for emoji in EmojiCatalog.all.prefix(ReactionEmojiMemory.recentLimit + 5).map(\.emoji) { ReactionEmojiMemory.record(emoji, defaults) }
        let recents = ReactionEmojiMemory.recents(defaults)
        XCTAssertEqual(recents.count, ReactionEmojiMemory.recentLimit)
        XCTAssertEqual(recents.first, EmojiCatalog.all[ReactionEmojiMemory.recentLimit + 4].emoji)
    }

    func testRecentsKeptByEarlierVersionsSurvive() {
        // Earlier versions stored a comma-joined list, newest first, under this key.
        defaults.set("🎉,🫶", forKey: "recentReactions")
        XCTAssertEqual(ReactionEmojiMemory.recents(defaults), ["🎉", "🫶"])
        ReactionEmojiMemory.record("🔥", defaults)
        XCTAssertEqual(defaults.string(forKey: "recentReactions"), "🔥,🎉,🫶")
        defaults.set("👍\u{FE0F},👍,\u{2764}", forKey: ReactionEmojiMemory.recentsKey)
        XCTAssertEqual(ReactionEmojiMemory.recents(defaults), ["👍", "❤️"], "as reactions on messages are spelled")
    }

    func testPreferredToneIsRememberedPerBaseAndClearedByTheBase() {
        XCTAssertNil(ReactionEmojiMemory.preferredTone(for: "👍", defaults))
        ReactionEmojiMemory.setPreferredTone("👍🏾", for: "👍", defaults)
        ReactionEmojiMemory.setPreferredTone("👋🏻", for: "👋", defaults)
        XCTAssertEqual(ReactionEmojiMemory.preferredTone(for: "👍", defaults), "👍🏾")
        XCTAssertEqual(ReactionEmojiMemory.preferredTone(for: "👋", defaults), "👋🏻")
        ReactionEmojiMemory.setPreferredTone("👍", for: "👍", defaults)
        XCTAssertNil(ReactionEmojiMemory.preferredTone(for: "👍", defaults))
        XCTAssertEqual(ReactionEmojiMemory.preferredTone(for: "👋", defaults), "👋🏻")
    }

    func testQuickReactionsKeepSixSlotsAndFallBackPerSlot() {
        XCTAssertEqual(ReactionEmojiMemory.quickReactions(defaults), ReactionEmojiMemory.quickDefaults)
        ReactionEmojiMemory.setQuickReactions(["🔥", "👍", "🎉"], defaults)
        XCTAssertEqual(ReactionEmojiMemory.quickReactions(defaults), ["🔥", "👍", "🎉", "😮", "😢", "🙏"])
        defaults.set("🔥,,abc,🫶", forKey: ReactionEmojiMemory.quickKey)
        XCTAssertEqual(ReactionEmojiMemory.quickReactions(defaults), ["🔥", "👍", "😂", "🫶", "😢", "🙏"], "a bad slot takes its default")
    }

    func testSavingTheDefaultsClearsTheSettingAndAnnouncesIt() {
        let changed = expectation(forNotification: ReactionEmojiMemory.quickReactionsChanged, object: nil)
        changed.expectedFulfillmentCount = 2
        ReactionEmojiMemory.setQuickReactions(["🔥"], defaults)
        XCTAssertNotNil(defaults.string(forKey: ReactionEmojiMemory.quickKey))
        ReactionEmojiMemory.setQuickReactions(ReactionEmojiMemory.quickDefaults, defaults)
        XCTAssertNil(defaults.string(forKey: ReactionEmojiMemory.quickKey))
        wait(for: [changed], timeout: 0)
    }
}

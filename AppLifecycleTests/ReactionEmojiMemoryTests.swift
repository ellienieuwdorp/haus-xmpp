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
}

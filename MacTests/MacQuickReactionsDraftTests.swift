import XCTest
@testable import HausXMPP

final class MacQuickReactionsDraftTests: XCTestCase {
    private let start = ["❤️", "👍", "😂", "😮", "😢", "🙏"]

    func testPickingReplacesTheSelectedSlotAndMovesOnWrappingAtTheEnd() {
        var draft = MacQuickReactionsDraft(start)
        XCTAssertEqual(draft.selection, 0, "the first slot starts selected")
        draft.place("🔥")
        XCTAssertEqual(draft.slots, ["🔥", "👍", "😂", "😮", "😢", "🙏"])
        XCTAssertEqual(draft.selection, 1)

        draft.select(5)
        draft.place("🎉")
        XCTAssertEqual(draft.slots, ["🔥", "👍", "😂", "😮", "😢", "🎉"])
        XCTAssertEqual(draft.selection, 0)
    }

    func testPickingAnEmojiFromAnotherSlotSwapsTheTwo() {
        var draft = MacQuickReactionsDraft(start)
        draft.select(1)
        draft.place("😢")
        XCTAssertEqual(draft.slots, ["❤️", "😢", "😂", "😮", "👍", "🙏"])
        XCTAssertEqual(draft.selection, 2)

        draft.place("😂")
        XCTAssertEqual(draft.slots, ["❤️", "😢", "😂", "😮", "👍", "🙏"], "the selected slot's own emoji changes nothing")
        XCTAssertEqual(draft.selection, 3)
    }

    func testResetRestoresTheDefaultsAndSelectsTheFirstSlot() {
        var draft = MacQuickReactionsDraft(["🔥", "🎉", "👀", "✅", "💯", "🤔"])
        draft.select(4)
        draft.select(9)
        XCTAssertEqual(draft.selection, 4, "an index outside the six is ignored")
        draft.reset()
        XCTAssertEqual(draft.slots, ReactionEmojiMemory.quickDefaults)
        XCTAssertEqual(draft.selection, 0)
    }
}

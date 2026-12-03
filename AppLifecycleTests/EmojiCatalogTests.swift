import XCTest
import XMPPProtocol
@testable import HausXMPP

final class EmojiCatalogTests: XCTestCase {
    func testEveryEntryIsAReactionTheWireAccepts() {
        let entries = EmojiCatalog.all
        XCTAssertGreaterThan(entries.count, 1_000)
        XCTAssertEqual(Set(entries.map(\.emoji)).count, entries.count, "no emoji twice")
        for entry in entries {
            XCTAssertTrue(MessageContent.isEmoji(entry.emoji), entry.name)
            XCTAssertEqual(MessageContent.canonicalEmoji(entry.emoji), entry.emoji, "received and sent alike: \(entry.name)")
        }
        // Components only mean something in a sequence.
        XCTAssertFalse(entries.contains { $0.emoji == "\u{1F3FB}" || $0.emoji == "\u{1F1F3}" })
    }

    func testTheQuickChoicesAreInTheCatalogue() {
        let emoji = Set(EmojiCatalog.all.map(\.emoji))
        for choice in ReactionEmojiMemory.quickDefaults { XCTAssertTrue(emoji.contains(choice), choice) }
    }

    func testKeycapsAreListedAndSkinTonesFoundByName() {
        XCTAssertTrue(EmojiCatalog.all.contains { $0.emoji == "1\u{FE0F}\u{20E3}" })
        XCTAssertFalse(EmojiCatalog.all.contains { $0.emoji == "👍🏽" }, "tones only in a search")
        let thumbs = EmojiCatalog.search("thumbs up").map(\.emoji)
        XCTAssertEqual(Array(thumbs.prefix(6)), ["👍", "👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿"])
        XCTAssertEqual(EmojiCatalog.search("thumbs up medium-dark").map(\.emoji), ["👍🏾"])
        // A text-presentation base takes the tone without its selector.
        XCTAssertTrue(EmojiCatalog.search("index pointing up dark").contains { $0.emoji == "\u{261D}\u{1F3FF}" })
        for entry in EmojiCatalog.search("skin tone") { XCTAssertTrue(MessageContent.isEmoji(entry.emoji), entry.name) }
    }

    func testAnEmojiTypedIntoTheSearchIsItsOwnResult() {
        // Joiner sequences have no name to search by.
        XCTAssertEqual(EmojiCatalog.search("🏳️‍🌈").map(\.emoji), ["🏳️‍🌈"])
        XCTAssertEqual(EmojiCatalog.search(" 👩🏽‍💻 🫶 👩🏽‍💻").map(\.emoji), ["👩🏽‍💻", "🫶"])
        XCTAssertEqual(EmojiCatalog.search("👍").first?.name, "thumbs up")
        // The text form of a pictograph means its emoji; a plain digit is not one.
        XCTAssertEqual(EmojiCatalog.search("\u{2764}").map(\.emoji), ["❤️"])
        let digit = EmojiCatalog.search("1")
        XCTAssertFalse(digit.contains { $0.emoji == "1" || $0.emoji == "1\u{FE0F}" })
        XCTAssertTrue(digit.allSatisfy { $0.name.contains("1") }, "found by name, as keycap: 1 is")
    }

    func testFacesComeFirstAndFlagsLast() {
        XCTAssertEqual(EmojiCatalog.all.first?.emoji, "😀")
        XCTAssertTrue(EmojiCatalog.all.last?.name.hasPrefix("flag: ") == true)
    }

    func testSearchMatchesEveryWordOfTheName() {
        XCTAssertTrue(EmojiCatalog.search("thumbs up").contains { $0.emoji == "👍" })
        XCTAssertTrue(EmojiCatalog.search("red heart").contains { $0.emoji == "❤️" })
        XCTAssertEqual(EmojiCatalog.search("flag japan").map(\.emoji), ["🇯🇵"])
        XCTAssertTrue(EmojiCatalog.search("no such emoji at all").isEmpty)
        XCTAssertEqual(EmojiCatalog.search("  ").count, EmojiCatalog.all.count)
    }

    func testSearchRanksExactNamesThenWordStartsThenAnyMatch() {
        let cat = EmojiCatalog.search("cat").map(\.emoji)
        XCTAssertEqual(cat.first, "🐈")
        // "cat" only inside a word: identification, application.
        XCTAssertEqual(Array(cat.suffix(2)), ["🪪", "🈸"])
        XCTAssertTrue(cat.contains("😺"))
    }

    func testCategoriesFollowUnicodeOrderAndCoverTheCatalogue() throws {
        let categories = EmojiCatalog.Category.allCases.map(EmojiCatalog.entries(in:))
        XCTAssertEqual(categories.flatMap { $0 }, EmojiCatalog.all)
        XCTAssertTrue(categories.allSatisfy { $0.count >= 50 }, "\(categories.map(\.count))")
        let firsts = categories.compactMap(\.first?.emoji)
        XCTAssertEqual(firsts, ["😀", "🐵", "🍇", "🎃", "🌍", "👓", "🏧", "🏁"])
        // People & Body joins the smileys, after them.
        let people = EmojiCatalog.entries(in: .smileysAndPeople).map(\.emoji)
        XCTAssertLessThan(try XCTUnwrap(people.firstIndex(of: "😀")), try XCTUnwrap(people.firstIndex(of: "👍")))
    }

    func testSkinTonesRoundTripThroughTheirBase() {
        let cases: [(base: String, tones: [String])] = [
            ("👍", ["👍🏻", "👍🏼", "👍🏽", "👍🏾", "👍🏿"]),
            ("👩‍💻", ["👩🏻‍💻", "👩🏼‍💻", "👩🏽‍💻", "👩🏾‍💻", "👩🏿‍💻"]),
            // The handshake between two people takes no tone of its own.
            ("🧑‍🤝‍🧑", ["🧑🏻‍🤝‍🧑🏻", "🧑🏼‍🤝‍🧑🏼", "🧑🏽‍🤝‍🧑🏽", "🧑🏾‍🤝‍🧑🏾", "🧑🏿‍🤝‍🧑🏿"]),
            // The tone replaces the presentation selector.
            ("\u{261D}\u{FE0F}", ["\u{261D}\u{1F3FB}", "\u{261D}\u{1F3FC}", "\u{261D}\u{1F3FD}", "\u{261D}\u{1F3FE}", "\u{261D}\u{1F3FF}"]),
        ]
        for (base, tones) in cases {
            XCTAssertEqual(EmojiCatalog.skinTones(of: base).map(\.emoji), tones, base)
            XCTAssertEqual(EmojiCatalog.skinTones(of: tones[2]).map(\.emoji), tones, base)
            for toned in tones { XCTAssertEqual(EmojiCatalog.base(of: toned), base, toned) }
        }
        XCTAssertEqual(EmojiCatalog.base(of: "🧑🏻‍🤝‍🧑🏿"), "🧑‍🤝‍🧑", "mixed tones")
        XCTAssertEqual(EmojiCatalog.base(of: "😀"), "😀")
        XCTAssertEqual(EmojiCatalog.skinTones(of: "😀"), [])
        XCTAssertEqual(EmojiCatalog.skinTones(of: "👨‍👩‍👧"), [], "families take no tone")
    }
}

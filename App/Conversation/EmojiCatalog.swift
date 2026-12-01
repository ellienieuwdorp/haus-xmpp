import CoreText
import Foundation
import XMPPProtocol

// Unicode's emoji list in CLDR order (EmojiCatalog.txt, derived from emoji-test.txt), less what this OS's emoji font
// cannot draw. Skin-toned forms are computed from their bases. An emoji typed or pasted into the search is its own
// result, so a sequence the list leaves out can still be chosen.
enum EmojiCatalog {
    struct Entry: Hashable, Sendable {
        let emoji: String
        let name: String
    }

    private struct Record: Sendable {
        let entry: Entry
        let category: Category
        let takesTones: Bool
    }

    private static let records: [Record] = {
        guard let url = Bundle.main.url(forResource: "EmojiCatalog", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let check = RenderCheck()
        var category: Category?
        var records: [Record] = []
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            if line.hasPrefix("@") {
                category = Category(unicodeGroup: line.dropFirst())
                continue
            }
            let fields = line.split(separator: "\t")
            guard let category, fields.count >= 2 else { continue }
            let emoji = String(fields[0])
            guard MessageContent.isEmoji(emoji), check.draws(emoji) else { continue }
            records.append(Record(entry: Entry(emoji: emoji, name: fields[1].lowercased()), category: category, takesTones: fields.count > 2))
        }
        return records
    }()

    private static let byCategory: [Category: [Entry]] = Dictionary(grouping: records, by: \.category).mapValues { $0.map(\.entry) }

    static let all: [Entry] = Category.allCases.flatMap { entries(in: $0) }

    private static let tones: [(modifier: Unicode.Scalar, name: String)] = [
        ("\u{1F3FB}", "light"), ("\u{1F3FC}", "medium-light"), ("\u{1F3FD}", "medium"), ("\u{1F3FE}", "medium-dark"), ("\u{1F3FF}", "dark"),
    ]

    // Every base that takes tones, with its five toned forms when the font draws all five.
    private static let tonedForms: [String: [Entry]] = {
        let check = RenderCheck()
        var forms: [String: [Entry]] = [:]
        for record in records where record.takesTones {
            let toned = tones.map { tone in
                Entry(emoji: toned(record.entry.emoji, tone.modifier), name: "\(record.entry.name): \(tone.name) skin tone")
            }
            if toned.allSatisfy({ MessageContent.isEmoji($0.emoji) && check.draws($0.emoji) }) { forms[record.entry.emoji] = toned }
        }
        return forms
    }()

    private static let baseOfToned: [String: String] = Dictionary(
        tonedForms.flatMap { base, toned in toned.map { ($0.emoji, base) } }, uniquingKeysWith: { first, _ in first }
    )

    private static let withTones: [Entry] = all.flatMap { [$0] + (tonedForms[$0.emoji] ?? []) }

    private static let names: [String: String] = Dictionary(withTones.map { ($0.emoji, $0.name) }, uniquingKeysWith: { first, _ in first })

    private static let baseSet: Set<String> = Set(all.map(\.emoji))

    // Exact names first, then names with a word starting with each query word, then names merely containing them.
    static func search(_ query: String) -> [Entry] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return all }
        let typed = query.filter { !$0.isWhitespace }.map { character -> String in
            // A pictograph typed in its text form (❤ without the emoji selector) means the emoji; an ASCII digit does not.
            guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first, scalar.properties.isEmoji, !scalar.isASCII,
                  !MessageContent.isEmoji(String(character)) else { return String(character) }
            return String(character) + "\u{FE0F}"
        }
        if typed.allSatisfy(MessageContent.isEmoji) {
            var seen = Set<String>()
            return typed.filter { seen.insert($0).inserted }.map { Entry(emoji: $0, name: names[$0] ?? TimelineReaction.name(for: $0)) }
        }
        let phrase = words.joined(separator: " ")
        var exact: [Entry] = [], wordStarts: [Entry] = [], contains: [Entry] = []
        for entry in withTones where words.allSatisfy(entry.name.contains) {
            if entry.name == phrase {
                exact.append(entry)
            } else {
                let nameWords = entry.name.split { $0.isWhitespace || ":,()“”".contains($0) }
                if words.allSatisfy({ word in nameWords.contains { $0.hasPrefix(word) } }) { wordStarts.append(entry) } else { contains.append(entry) }
            }
        }
        return exact + wordStarts + contains
    }

    // The catalogue's name for an emoji or one of its toned forms; nil for anything it does not list.
    static func name(of emoji: String) -> String? {
        names[emoji]
    }

    // Base forms only, in the order the picker shows them.
    static func entries(in category: Category) -> [Entry] {
        byCategory[category] ?? []
    }

    // The five toned forms of a modifiable emoji, light to dark; empty when it takes no tone or the font lacks one.
    // A group of people gets the five forms with everyone in the same tone.
    static func skinTones(of emoji: String) -> [Entry] {
        tonedForms[base(of: emoji)] ?? []
    }

    static func base(of emoji: String) -> String {
        if let base = baseOfToned[emoji] { return base }
        // Mixed tones (🧑🏻‍🤝‍🧑🏿) have no form of their own in the catalogue.
        let stripped = String(String.UnicodeScalarView(emoji.unicodeScalars.filter { !$0.properties.isEmojiModifier }))
        return baseSet.contains(stripped) ? stripped : emoji
    }

    // The tone follows each person in the emoji and replaces the presentation selector after it; the handshake joining
    // a group (🧑🏻‍🤝‍🧑🏻) stays untoned.
    private static func toned(_ emoji: String, _ modifier: Unicode.Scalar) -> String {
        let scalars = Array(emoji.unicodeScalars)
        let group = scalars.filter(\.properties.isEmojiModifierBase).count > 1
        var result = String.UnicodeScalarView()
        var afterTone = false
        for scalar in scalars {
            if afterTone && scalar == "\u{FE0F}" {
                afterTone = false
                continue
            }
            result.append(scalar)
            afterTone = scalar.properties.isEmojiModifierBase && !(group && scalar == "\u{1F91D}")
            if afterTone { result.append(modifier) }
        }
        return String(result)
    }

    // Drawn as one emoji: every glyph from the emoji font (a scalar it lacks falls back to another font) and only one
    // that advances (a sequence it lacks falls apart into several emoji; a couple is two layered glyphs, one advancing).
    private struct RenderCheck {
        private let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 20, nil)

        func draws(_ emoji: String) -> Bool {
            let string = NSAttributedString(string: emoji, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            guard let runs = CTLineGetGlyphRuns(CTLineCreateWithAttributedString(string)) as? [CTRun] else { return false }
            var advancing = 0
            for run in runs {
                let used = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as AnyObject?
                guard let used, CFEqual(used, font) else { return false }
                var advances = [CGSize](repeating: .zero, count: CTRunGetGlyphCount(run))
                CTRunGetAdvances(run, CFRange(location: 0, length: 0), &advances)
                advancing += advances.filter { $0.width > 0 }.count
            }
            return advancing == 1
        }
    }
}

extension EmojiCatalog {
    enum Category: CaseIterable, Sendable {
        case smileysAndPeople, animalsAndNature, foodAndDrink, activities, travelAndPlaces, objects, symbols, flags

        // Unicode's groups, with Smileys & Emotion and People & Body as one; its Component group has no category.
        init?(unicodeGroup: Substring) {
            switch unicodeGroup {
            case "Smileys & Emotion", "People & Body": self = .smileysAndPeople
            case "Animals & Nature": self = .animalsAndNature
            case "Food & Drink": self = .foodAndDrink
            case "Activities": self = .activities
            case "Travel & Places": self = .travelAndPlaces
            case "Objects": self = .objects
            case "Symbols": self = .symbols
            case "Flags": self = .flags
            default: return nil
            }
        }

        var title: String {
            switch self {
            case .smileysAndPeople: "Smileys & People"
            case .animalsAndNature: "Animals & Nature"
            case .foodAndDrink: "Food & Drink"
            case .activities: "Activities"
            case .travelAndPlaces: "Travel & Places"
            case .objects: "Objects"
            case .symbols: "Symbols"
            case .flags: "Flags"
            }
        }

        var symbol: String {
            switch self {
            case .smileysAndPeople: "face.smiling"
            case .animalsAndNature: "pawprint"
            case .foodAndDrink: "fork.knife"
            case .activities: "soccerball"
            case .travelAndPlaces: "car"
            case .objects: "lightbulb"
            case .symbols: "heart"
            case .flags: "flag"
            }
        }
    }
}

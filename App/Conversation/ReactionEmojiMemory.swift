import Foundation

// Recent picks and preferred skin tones for the reaction pickers on iPhone and Mac, newest first.
enum ReactionEmojiMemory {
    static let recentsKey = "recentReactions"
    static let tonesKey = "preferredReactionTones"
    static let recentLimit = 50

    static func recents(_ defaults: UserDefaults = .standard) -> [String] {
        (defaults.string(forKey: recentsKey) ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    static func record(_ emoji: String, _ defaults: UserDefaults = .standard) {
        let list = [emoji] + recents(defaults).filter { $0 != emoji }
        defaults.set(list.prefix(recentLimit).joined(separator: ","), forKey: recentsKey)
    }

    // The toned form last chosen for a base emoji; nil means the base itself.
    static func preferredTone(for base: String, _ defaults: UserDefaults = .standard) -> String? {
        (defaults.dictionary(forKey: tonesKey) as? [String: String])?[base]
    }

    static func setPreferredTone(_ emoji: String, for base: String, _ defaults: UserDefaults = .standard) {
        var tones = defaults.dictionary(forKey: tonesKey) as? [String: String] ?? [:]
        tones[base] = emoji == base ? nil : emoji
        defaults.set(tones, forKey: tonesKey)
    }
}

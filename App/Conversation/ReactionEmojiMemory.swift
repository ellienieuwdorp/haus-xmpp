import Foundation
import XMPPProtocol

// Recent picks and preferred skin tones for the reaction pickers on iPhone and Mac, newest first.
enum ReactionEmojiMemory {
    static let recentsKey = "recentReactions"
    static let tonesKey = "preferredReactionTones"
    static let recentLimit = 50
    static let quickKey = "quickReactions"
    static let quickDefaults = ["❤️", "👍", "😂", "😮", "😢", "🙏"]
    static let quickReactionsChanged = Notification.Name("ReactionEmojiMemory.quickReactionsChanged")

    // A slot that is missing or holds no single emoji takes the default in its position.
    static func quickReactions(_ defaults: UserDefaults = .standard) -> [String] {
        let saved = (defaults.string(forKey: quickKey) ?? "").split(separator: ",", omittingEmptySubsequences: false)
            .map { MessageContent.canonicalEmoji(String($0)) }
        return quickDefaults.indices.map { index in
            guard index < saved.count, MessageContent.isEmoji(saved[index]) else { return quickDefaults[index] }
            return saved[index]
        }
    }

    // Saving the defaults clears the setting, so a later change of defaults reaches everyone who never customised.
    static func setQuickReactions(_ emoji: [String], _ defaults: UserDefaults = .standard) {
        let filled = quickDefaults.indices.map { index in
            index < emoji.count && MessageContent.isEmoji(emoji[index]) ? emoji[index] : quickDefaults[index]
        }
        if filled == quickDefaults {
            defaults.removeObject(forKey: quickKey)
        } else {
            defaults.set(filled.joined(separator: ","), forKey: quickKey)
        }
        NotificationCenter.default.post(name: quickReactionsChanged, object: nil)
    }

    static func recents(_ defaults: UserDefaults = .standard) -> [String] {
        var seen = Set<String>()
        return (defaults.string(forKey: recentsKey) ?? "").split(separator: ",").map { MessageContent.canonicalEmoji(String($0)) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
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

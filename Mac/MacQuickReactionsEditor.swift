import Foundation

// The emoji picker's working copy of the quick reactions while they are edited; nothing is stored until it is saved.
struct MacQuickReactionsDraft: Equatable {
    private(set) var slots: [String]
    private(set) var selection = 0

    init(_ slots: [String]) {
        self.slots = slots
    }

    mutating func select(_ index: Int) {
        guard slots.indices.contains(index) else { return }
        selection = index
    }

    // An emoji already in another slot trades places with the selected one, so the six stay distinct.
    mutating func place(_ emoji: String) {
        guard !slots.isEmpty else { return }
        if let other = slots.firstIndex(of: emoji), other != selection {
            slots.swapAt(other, selection)
        } else {
            slots[selection] = emoji
        }
        selection = (selection + 1) % slots.count
    }

    mutating func reset() {
        slots = ReactionEmojiMemory.quickDefaults
        selection = 0
    }
}

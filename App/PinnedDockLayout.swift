import CoreGraphics
import Foundation

enum PinnedDockLayout {
    static let avatarSize: CGFloat = 62
    static let columnWidth: CGFloat = 76
    static let spacing: CGFloat = 8
    static let edgeInset: CGFloat = 16
    static let centredLimit = 4
    static let capsuleFaceLimit = 3
    // Past this much vertical travel a dragged pin is outside the dock, and dropping it there puts it back.
    static let dropOutsideDistance: CGFloat = 72

    enum Arrangement: Equatable { case centred, carousel }

    // Four 76 pt columns fit between the gutters of a 375 pt screen; a fifth tile scrolls, its neighbour half cut.
    static func arrangement(tileCount: Int) -> Arrangement { tileCount <= centredLimit ? .centred : .carousel }

    static var pitch: CGFloat { columnWidth + spacing }

    // The tiles wholly inside a carousel scrolled to `offset`, its content starting `edgeInset` in.
    static func fullyVisible(count: Int, offset: CGFloat, width: CGFloat) -> Range<Int> {
        guard count > 0, width > 0 else { return 0..<0 }
        let tolerance: CGFloat = 0.5
        let indices = (0..<count).filter { index in
            let start = edgeInset + CGFloat(index) * pitch
            return start >= offset - tolerance && start + columnWidth <= offset + width + tolerance
        }
        guard let first = indices.first, let last = indices.last else { return 0..<0 }
        return first..<(last + 1)
    }

    struct EdgeMarker: Equatable {
        let unread: Int
        let target: Int
    }

    // Counts messages, not pins, and points at the nearest unread pin beyond each edge.
    static func edgeMarkers(unread: [Int], visible: Range<Int>) -> (leading: EdgeMarker?, trailing: EdgeMarker?) {
        guard !visible.isEmpty else { return (nil, nil) }
        let before = unread.indices.filter { $0 < visible.lowerBound && unread[$0] > 0 }
        let after = unread.indices.filter { $0 >= visible.upperBound && unread[$0] > 0 }
        let leading = before.last.map { EdgeMarker(unread: before.reduce(0) { $0 + unread[$1] }, target: $0) }
        let trailing = after.first.map { EdgeMarker(unread: after.reduce(0) { $0 + unread[$1] }, target: $0) }
        return (leading, trailing)
    }

    // What a pin adds to the edge marker and the capsule: muted and blocked pins keep their counts to themselves.
    static func loudUnread(_ count: Int, isMuted: Bool, isBlocked: Bool) -> Int { isMuted || isBlocked ? 0 : max(count, 0) }

    static func capsuleFaces<Pin>(_ pins: [Pin]) -> [Pin] { Array(pins.prefix(capsuleFaceLimit)) }

    static func unreadTotal(_ unread: [Int]) -> Int { unread.reduce(0) { $0 + max($1, 0) } }

    static func dropIndex(from: Int, translation: CGFloat, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(from + Int((translation / pitch).rounded()), 0), count - 1)
    }

    static func shift(of index: Int, from: Int, to: Int) -> CGFloat {
        if from < to, index > from, index <= to { return -pitch }
        if from > to, index >= to, index < from { return pitch }
        return 0
    }

    // `Array.move(fromOffsets:toOffset:)` counts the destination before the item leaves.
    static func moveOffset(from: Int, to: Int) -> Int { to > from ? to + 1 : to }

    static func accessibilityValue(unread: Int, isMuted: Bool, isTyping: Bool, isBlocked: Bool) -> String {
        [unread > 0 ? "\(unread) unread" : nil, isTyping ? "Typing" : nil, isMuted ? "Muted" : nil, isBlocked ? "Blocked" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

// A short downward scroll folds the pins into the bar's capsule; an upward scroll, the top or the capsule's tap stands
// them back up. Stopping alone never does, so pins don't pop in over the row being read.
struct DockFold: Equatable {
    static let foldTravel: CGFloat = 36
    static let unfoldTravel: CGFloat = 12

    private(set) var isFolded = false
    private var anchor: CGFloat = 0
    private var last: CGFloat = 0
    private var goingDown = true
    private var bottomInset: CGFloat?

    // `offset` and `top`: the list's content offset now and at rest at the top. Moves the person didn't make, and any
    // move while the bar's folding changes the bottom inset (the list's end shifts to fit), only move the anchor.
    mutating func scrolled(to offset: CGFloat, top: CGFloat, bottomInset: CGFloat = 0, byPerson: Bool) {
        defer { last = offset; self.bottomInset = bottomInset }
        let barMoved = self.bottomInset.map { $0 != bottomInset } ?? false
        if offset <= top + 1 {
            isFolded = false
            anchor = offset
            goingDown = true
            return
        }
        guard byPerson, !barMoved else { anchor = offset; return }
        let down = offset > last
        if offset != last, down != goingDown {
            goingDown = down
            anchor = last
        }
        if goingDown, !isFolded, offset - anchor >= Self.foldTravel { isFolded = true }
        if !goingDown, isFolded, anchor - offset >= Self.unfoldTravel { isFolded = false }
    }

    mutating func unfold() {
        isFolded = false
        anchor = last
    }
}

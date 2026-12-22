import Foundation

// One per table, as its revisions are, shared by its two measurers so the main thread finds what the queue measured.
final class MacNaturalWidths: @unchecked Sendable {
    struct Widths {
        let footer: CGFloat
        let author: CGFloat
        let pills: [CGFloat]
    }

    // The text laid out at `width`: its widest line and its height. Greedy line breaking breaks the same lines at any
    // width from `widest` to `width`, so the wrap answers for all of them.
    struct Wrap {
        let width: CGFloat
        let widest: CGFloat
        let height: CGFloat

        func holds(_ width: CGFloat) -> Bool { widest <= width && width <= self.width }
    }

    private struct Entry {
        let revision: Int
        let widths: Widths
        // Measured only for a row that may take its text's width, never for one with a fixed preview width.
        var unwrapped: Wrap?
        // The last few caps' wraps, so a resize back and forth measures nothing.
        var wraps: [Wrap] = []
    }

    private static let keptWraps = 3
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func widths(_ id: String, revision: Int) -> Widths? {
        lock.withLock { entries[id].flatMap { $0.revision == revision ? $0.widths : nil } }
    }

    func store(_ id: String, revision: Int, widths: Widths) {
        lock.withLock { entries[id] = Entry(revision: revision, widths: widths) }
    }

    func forget(_ ids: [String]) {
        lock.withLock { for id in ids { entries[id] = nil } }
    }

    func unwrapped(_ id: String, revision: Int) -> Wrap? {
        lock.withLock { entries[id].flatMap { $0.revision == revision ? $0.unwrapped : nil } }
    }

    // A wrap whose lines are those at `width`.
    func wrap(_ id: String, revision: Int, holding width: CGFloat) -> Wrap? {
        lock.withLock {
            guard let entry = entries[id], entry.revision == revision else { return nil }
            if let unwrapped = entry.unwrapped, unwrapped.holds(width) { return unwrapped }
            return entry.wraps.last { $0.holds(width) }
        }
    }

    func store(_ id: String, revision: Int, unwrapped: Wrap) {
        lock.withLock { if entries[id]?.revision == revision { entries[id]?.unwrapped = unwrapped } }
    }

    func store(_ id: String, revision: Int, wrap: Wrap) {
        lock.withLock {
            guard var entry = entries[id], entry.revision == revision else { return }
            entry.wraps = Array((entry.wraps + [wrap]).suffix(Self.keptWraps))
            entries[id] = entry
        }
    }
}

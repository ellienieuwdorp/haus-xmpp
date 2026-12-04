import Foundation
import os

/// IDs for received messages. A timeline sorts messages with one time by ID, and servers may stamp whole seconds, so IDs
/// ascend in the order the messages are stored, which is the order the server sent or archived them.
public enum IncomingMessageID {
    @TaskLocal private static var olderPage: UInt64?
    private static let clock = OSAllocatedUnfairLock(initialState: UInt64(0))

    /// `body` stores one archive page read backwards, in the page's own order. Its messages are older than every stored
    /// one, earlier pages read backwards included, so their IDs sort before all of those.
    public nonisolated(nonsending) static func olderPage<T>(_ body: nonisolated(nonsending) () async throws -> T) async rethrows -> T {
        try await $olderPage.withValue(tick(), operation: body)
    }

    // An RFC 9562 version 8 UUID: 60 bits of order, then 62 bits that order one page read backwards and are random otherwise.
    public static func next() -> String {
        let middle: UInt64 = 1 << 59, now = tick()
        let order: UInt64, rest: UInt64
        if let olderPage {
            order = middle - olderPage
            rest = (now - olderPage) << 22 | UInt64.random(in: 0..<(1 << 22))
        } else {
            order = middle + now
            rest = UInt64.random(in: 0..<(1 << 62))
        }
        let high = (order >> 12) << 16 | 0x8000 | order & 0xFFF, low = 1 << 63 | rest & ((1 << 62) - 1)
        return withUnsafeBytes(of: (high.bigEndian, low.bigEndian)) { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)).uuidString }
    }

    // Microseconds since 1970, never the same twice in a process even when the clock steps back.
    private static func tick() -> UInt64 {
        clock.withLock { last in
            last = max(last + 1, UInt64(max(0, Date().timeIntervalSince1970) * 1_000_000))
            return last
        }
    }
}

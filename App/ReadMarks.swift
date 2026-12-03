import Foundation
import MessageStore

// A timeline reports every message it shows. The read pointer follows at once, one write at a time and only for the
// newest message seen meanwhile. Telling anyone else (other devices, the peer, the chat list) happens at once after a
// pause and then at most once an interval.
@MainActor final class ReadMarks {
    struct Seen: Equatable, Sendable {
        let accountID: String, chatID: String, messageID: String
        // What the peer's marker names, if anything: a placeholder has no wire ID, so the newest readable message up to the
        // seen one, and only an encrypted one.
        let markerID: String?

        init(_ message: StoredMessage, in messages: some BidirectionalCollection<StoredMessage>) {
            accountID = message.accountID; chatID = message.chatID; messageID = message.id
            let readable = messages.last { !$0.isOutgoing && $0.unreadableReason == nil }
            markerID = readable.flatMap { $0.encryptionProfile == "modern" || $0.encryptionProfile == "legacy" ? $0.id : nil }
        }
    }
    struct Recorded: Equatable { let seen: Seen; let moved: Bool }

    static let interval: Duration = .seconds(1)
    private let clock: any Clock<Duration>
    private let record: (Seen) async -> Bool
    private let announce: (Recorded) -> Void
    private var unrecorded: [Seen] = []
    private var unannounced: [Recorded] = []
    private var isRecording = false
    private var pause: Task<Void, Never>?

    init(clock: any Clock<Duration> = ContinuousClock(), record: @escaping (Seen) async -> Bool, announce: @escaping (Recorded) -> Void) {
        self.clock = clock; self.record = record; self.announce = announce
    }

    func saw(_ seen: Seen) {
        unrecorded.removeAll { $0.chatID == seen.chatID && $0.accountID == seen.accountID }
        unrecorded.append(seen)
        guard !isRecording else { return }
        isRecording = true
        Task { await drain() }
    }

    // Synchronous, so what was read is announced before a background transition refuses new work. A write still running
    // announces as it ends.
    func flush() {
        pause?.cancel()
        pause = nil
        announceAll()
    }

    private func drain() async {
        while !unrecorded.isEmpty {
            let seen = unrecorded.removeFirst()
            let moved = await record(seen)
            let earlier = unannounced.firstIndex { $0.seen.chatID == seen.chatID && $0.seen.accountID == seen.accountID }
            let pending = earlier.map { unannounced.remove(at: $0).moved } ?? false
            unannounced.append(Recorded(seen: seen, moved: moved || pending))
            if pause == nil { announceThenPause() }
        }
        isRecording = false
    }

    private func announceThenPause() {
        announceAll()
        pause = Task { [weak self, clock] in
            do { try await clock.sleep(for: Self.interval) } catch { return }
            self?.pauseEnded()
        }
    }

    private func pauseEnded() {
        pause = nil
        if !unannounced.isEmpty { announceThenPause() }
    }

    private func announceAll() {
        let due = unannounced
        unannounced = []
        due.forEach(announce)
    }
}

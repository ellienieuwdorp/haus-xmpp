import Foundation
import MessageStore
import Observation

// The open chat's first unread message, captured as the chat opens and as reading starts again. Reading never moves it;
// older unread messages arriving late move it earlier.
@MainActor @Observable final class OpenChatUnread {
    enum CatchUp { case offline, running, finished }

    struct Load {
        // The boundary this load asked the store about, and the older of it and `firstUnread` as stored.
        var asked: String?
        var oldest: String?
        var firstUnread: String?
        var messages: [ChatMessage]
        var catchUp: CatchUp
        var uptime: Duration
    }

    private struct Left { let newestReceived: String? }

    // A catch-up that never finishes stops holding the newest messages back this long after the stream came online.
    static let catchUpLimit: Duration = .seconds(60)
    private static let context = 50

    private(set) var firstID: String?
    // The timeline follows the newest only until the divider reaches the top: what came in was not read live.
    private(set) var holdsNewest = false
    private(set) var count = 0

    // Of the last load; `firstID` is the oldest loaded message when the window ends before it.
    @ObservationIgnored private(set) var boundary: String?
    @ObservationIgnored private var isReading: Bool?
    @ObservationIgnored private var catchingUp = true
    @ObservationIgnored private var catchUpEnds: Duration?
    // The newest received message as the user stopped reading; another one by the next load is a new capture.
    @ObservationIgnored private var left: Left?
    @ObservationIgnored private var sent = false
    @ObservationIgnored private var seenID: String?

    // Before the first frame, from the chat list, which may be behind the store.
    func opened(firstUnread: String?, count: Int) {
        capture(firstUnread, holds: firstUnread != nil)
        counted(count)
        (catchingUp, catchUpEnds, left, sent, seenID) = (true, nil, nil, false, nil)
    }

    func closed() {
        opened(firstUnread: nil, count: 0)
        isReading = nil
    }

    // True when reading started again, rather than with the chat.
    func setReading(_ reading: Bool, newestReceived: String?) -> Bool {
        guard isReading != reading else { return false }
        let restarted = isReading == false
        if isReading == true { left = Left(newestReceived: newestReceived) }
        isReading = reading
        if restarted { (catchingUp, catchUpEnds, seenID) = (true, nil, nil) }
        return restarted
    }

    var isBeingRead: Bool { isReading == true }

    // Only a message newer than the last one seen moves anything.
    func sees(_ id: String, in messages: [ChatMessage], at index: Int) -> Bool {
        if let seenID, let last = messages.lastIndex(where: { $0.id == seenID }), last >= index { return false }
        seenID = id
        return true
    }

    func forgetSeen() { seenID = nil }

    // The divider goes in the update that shows the message.
    func messageSent() {
        sent = true
        endCatchUp()
    }

    func counted(_ unread: Int) {
        if unread != count { count = unread }
    }

    func loaded(_ load: Load) {
        let reading = isReading == true
        expireCatchUp(load, reading: reading)
        let capturing = !reading || catchingUp
        var next = boundary
        if sent {
            next = nil
            sent = false
        } else if load.asked == boundary {
            let newest = load.messages.last { !$0.isOutgoing }?.id
            if let left, left.newestReceived != newest {
                next = load.firstUnread
                self.left = nil
            } else if boundary != nil {
                next = load.oldest
            } else if capturing {
                next = load.firstUnread
            }
        }
        capture(next, holds: capturing && next != nil, messages: load.messages)
        if reading, load.catchUp == .finished { endCatchUp() }
    }

    // The newest messages to load so the window reaches the boundary and some of what precedes it.
    static func window(_ window: Int, reaching position: MessagePosition?, ceiling: Int) -> Int {
        min(ceiling, max(window, position.map { $0.newerCount + 1 + context } ?? 0))
    }

    private func expireCatchUp(_ load: Load, reading: Bool) {
        guard reading, catchingUp, load.catchUp == .running else {
            catchUpEnds = nil
            return
        }
        let end = catchUpEnds ?? load.uptime + Self.catchUpLimit
        catchUpEnds = end
        if load.uptime >= end { endCatchUp() }
    }

    private func endCatchUp() { (catchingUp, catchUpEnds, left) = (false, nil, nil) }

    private func capture(_ id: String?, holds: Bool, messages: [ChatMessage] = []) {
        boundary = id
        let shown = id.flatMap { id in messages.isEmpty || messages.contains { $0.id == id } ? id : messages.first?.id }
        if shown != firstID { firstID = shown }
        if holds != holdsNewest { holdsNewest = holds }
    }
}

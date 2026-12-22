import Foundation
import MessageStore
import Observation

// The open chat's first unread message, captured as the chat opens and as reading starts again. Reading never moves it;
// older unread messages arriving late move it earlier.
@MainActor @Observable final class OpenChatUnread {
    enum CatchUp { case offline, running, finished }
    private enum Jump { case none, underway, landed }

    struct Load {
        // The boundary this load asked the store about, and the older of it and `firstUnread` as stored.
        var asked: String?
        var oldest: String?
        var firstUnread: String?
        var newestReceived: String?
        var catchUp: CatchUp
        var uptime: Duration
    }

    private struct Left { let newestReceived: String? }

    // A catch-up that never finishes stops holding the newest messages back this long after the stream came online.
    static let catchUpLimit: Duration = .seconds(60)
    nonisolated static let context = 50

    private(set) var firstID: String?
    // The timeline follows the newest only until the divider reaches the top: what came in was not read live.
    private(set) var holdsNewest = false
    private(set) var count = 0

    @ObservationIgnored private(set) var boundary: String?
    @ObservationIgnored private var isReading: Bool?
    @ObservationIgnored private var catchingUp = true
    @ObservationIgnored private var catchUpEnds: Duration?
    // The newest received message as the user stopped reading; another one by the next load is a new capture.
    @ObservationIgnored private var left: Left?
    @ObservationIgnored private var sent = false
    @ObservationIgnored private var seen: ChatLibraryCursor?
    // The reader went elsewhere in the chat, so a load no longer takes them to the first unread message.
    @ObservationIgnored private var passedUnread = false
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var nextUnread: String?
    @ObservationIgnored private var jumping = Jump.none

    // Before the first frame, from the chat list, which may be behind the store.
    func opened(firstUnread: String?, count: Int) {
        capture(firstUnread, holds: firstUnread != nil)
        counted(count, from: firstUnread)
        (catchingUp, catchUpEnds, left, sent, seen, isLoaded, jumping, passedUnread) = (true, nil, nil, false, nil, false, .none, false)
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
        if restarted { (catchingUp, catchUpEnds, seen, passedUnread) = (true, nil, nil, false) }
        return restarted
    }

    var isBeingRead: Bool { isReading == true }

    var opensAtUnread: Bool { !passedUnread && (isReading != true || catchingUp) }

    // By place in the chat, as an older message can be shown with the newest one seen far outside the loaded messages.
    func sees(_ message: ChatMessage) -> Bool {
        let place = ChatLibraryCursor(message)
        if let seen, place <= seen { return false }
        seen = place
        return true
    }

    func forgetSeen() { seen = nil }

    // The divider goes in the update that shows the message.
    func messageSent() { (sent, jumping, passedUnread) = (true, .none, true) }

    func counted(_ unread: Int, from first: String?) {
        nextUnread = first
        if unread != count { count = unread }
    }

    func counted(_ chat: ChatSummary?) { counted(chat?.unreadCount ?? 0, from: chat?.firstUnreadID) }

    // Nothing counts as read until the jump lands, nor then while unread messages it passed over are above the screen.
    func jump() { (jumping, passedUnread) = (.underway, true) }

    func landed() { if jumping == .underway { jumping = .landed } }

    func wentToNewest() { (jumping, passedUnread) = (.none, true) }

    func reads(unlessAbove isAbove: (String) -> Bool) -> Bool {
        if jumping == .underway { return false }
        if jumping == .landed, let nextUnread, isAbove(nextUnread) { return false }
        jumping = .none
        return true
    }

    func loaded(_ load: Load) {
        let reading = isReading == true
        expireCatchUp(load, reading: reading)
        let capturing = !reading || catchingUp
        let newest = load.newestReceived
        let opening = !isLoaded && seen == nil
        isLoaded = true
        var next = boundary
        if sent {
            next = nil
            sent = false
            // What the catch-up still brings gets a divider of its own.
            left = capturing ? Left(newestReceived: newest) : nil
        } else if load.asked == boundary {
            if let left, left.newestReceived != newest {
                next = load.firstUnread
                self.left = nil
            } else if opening {
                next = load.firstUnread
            } else if boundary != nil {
                next = load.oldest
            } else if capturing, left == nil {
                next = load.firstUnread
            }
        }
        capture(next, holds: capturing && next != nil)
        if reading, load.catchUp == .finished { endCatchUp() }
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

    private func capture(_ id: String?, holds: Bool) {
        boundary = id
        if id != firstID { firstID = id }
        if holds != holdsNewest { holdsNewest = holds }
    }
}

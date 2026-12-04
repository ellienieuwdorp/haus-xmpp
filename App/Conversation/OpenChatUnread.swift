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
        var messages: [ChatMessage]
        var catchUp: CatchUp
        var uptime: Duration
    }

    private struct Left { let newestReceived: String? }

    // A catch-up that never finishes stops holding the newest messages back this long after the stream came online.
    static let catchUpLimit: Duration = .seconds(60)
    private nonisolated static let context = 50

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
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var nextUnread: String?
    @ObservationIgnored private var jumping = Jump.none

    // Before the first frame, from the chat list, which may be behind the store.
    func opened(firstUnread: String?, count: Int) {
        capture(firstUnread, holds: firstUnread != nil)
        counted(count, from: firstUnread)
        (catchingUp, catchUpEnds, left, sent, seenID, isLoaded, jumping) = (true, nil, nil, false, nil, false, .none)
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

    func sees(_ id: String, in messages: [ChatMessage], at index: Int) -> Bool {
        if let seenID, let last = messages.lastIndex(where: { $0.id == seenID }), last >= index { return false }
        seenID = id
        return true
    }

    func forgetSeen() { seenID = nil }

    // The divider goes in the update that shows the message.
    func messageSent() { (sent, jumping) = (true, .none) }

    func counted(_ unread: Int, from first: String?) {
        nextUnread = first
        if unread != count { count = unread }
    }

    func counted(_ chat: ChatSummary?) { counted(chat?.unreadCount ?? 0, from: chat?.firstUnreadID) }

    // Nothing counts as read until the jump lands, nor then while unread messages it passed over are above the screen.
    func jump() { jumping = .underway }

    func landed() { if jumping == .underway { jumping = .landed } }

    func wentToNewest() { jumping = .none }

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
        let newest = load.messages.last { !$0.isOutgoing }?.id
        let opening = !isLoaded && seenID == nil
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
        capture(next, holds: capturing && next != nil, messages: load.messages)
        if reading, load.catchUp == .finished { endCatchUp() }
    }

    // The newest messages to load so the window reaches the boundary and some of what precedes it.
    nonisolated static func window(_ window: Int, reaching position: MessagePosition?, ceiling: Int) -> Int {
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

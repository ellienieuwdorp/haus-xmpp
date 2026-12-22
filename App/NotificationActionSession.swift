import Foundation
import XMPPProtocol

// In front the app's live session; in the background the store's lease and a connection that ends at the budget's deadline.
@MainActor final class NotificationActionSession {
    let account: String
    let isForeground: Bool
    let budget: NotificationActionBudget
    var client: XMPPClient?
    var consumer: Task<Void, Never>?
    var watchdog: Task<Void, any Error>?
    var releaseLifecycle: AsyncStream<Void>.Continuation?
    // `acquiringLease` covers the call in flight, whose lock may already be held before the main actor hears of it.
    var holdsLease = false
    var acquiringLease = false
    private(set) var aborted = false
    // Only after `initialize`, as the app's `.ready`, is anything sealed or sent.
    var ready = false
    var joinedRooms: Set<String> = []
    var restoration: Task<Void, Never>?

    init(account: String, isForeground: Bool, budget: NotificationActionBudget) {
        self.account = account; self.isForeground = isForeground; self.budget = budget
    }

    var isOver: Bool { aborted || ContinuousClock.now >= budget.deadline }

    func abort() {
        aborted = true
        restoration?.cancel()
        Task { [client] in await client?.disconnect() }
    }
}

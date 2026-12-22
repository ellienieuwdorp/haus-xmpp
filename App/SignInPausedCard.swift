import SwiftUI

struct SignInOutcome {
    // Why the last attempt to connect failed, the app's own retries included. Shown on the sign-in page.
    var problem: SignInProblem?
    // The server offered a weaker sign-in than before and got no password. Outlives the retries, unlike `session`.
    var paused = false
}

extension AppModel {
    var signInProblem: SignInProblem? {
        get { signInOutcome.problem }
        set { signInOutcome.problem = newValue }
    }

    var signInPaused: Bool {
        get { signInOutcome.paused }
        set { signInOutcome.paused = newValue }
    }

    var showsSignInPaused: Bool { signInPaused && !userWantsOffline }

    // A paused app cannot fetch what was pushed, so the extension must not leave it to the app.
    var expectsConnection: Bool { wantsConnection && !signInPaused && !reconnection.isPaused }

    // The sign-in page announces a manual attempt's outcome itself.
    func pauseSignIn(announced: Bool) {
        guard !signInPaused else { return }
        signInPaused = true
        if announced { AccessibilityNotification.Announcement(SignInPausedCard.title).post() }
    }
}

struct SignInPausedCard: View {
    let model: AppModel

    var body: some View {
        ReviewCard(symbol: "lock.trianglebadge.exclamationmark", title: Self.title, message: Self.message(domain: model.accountDomain),
                   primary: .init(title: "Try Again", identifier: "signInPaused.retry") { model.networkBecameReachable() })
            .accessibilityIdentifier("signInPaused.card")
    }

    static let title = "Connection paused"

    static func message(domain: String) -> String {
        "\(domain) no longer offers the secure sign-in this account used before, so your password wasn’t sent. "
            + "Haus keeps trying and reconnects when it’s back."
    }
}

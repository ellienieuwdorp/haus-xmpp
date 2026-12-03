import Foundation
import os
import XMPPProtocol

extension SessionEngine {
    static let pathSettling: Duration = .seconds(1)

    /// The system reported another network path. The stream may be dead on the old one without an error, so it has to
    /// answer; a silent one ends and the owner reconnects. Every change starts over: a burst sends one probe, and a slow
    /// stream has the whole limit on the path it ended up on. Without a usable path there is nothing to ask, and a stream
    /// ended in a background grace cannot come back, so there `resumeForeground` asks instead.
    public func networkPathChanged(usable: Bool) {
        pathUsable = usable
        pathProbe?.cancel()
        pathProbe = nil
        guard usable, streamOnline, backgroundPhase == .foreground, !quiescing, let client else { return }
        let clock = clock, probe = probeStream, settled = clock.now() + Self.pathSettling
        pathProbe = Task {
            guard (try? await clock.sleep(settled)) != nil else { return }
            let alive = await probe(client)
            guard !Task.isCancelled else { return }
            Self.syncLog.notice("probe after a path change answered=\(alive, privacy: .public)")
        }
    }
}

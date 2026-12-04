import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

extension AnimatedImagePlayback {
    // Then it rests on its first frame, so an open chat full of animations goes quiet.
    static let timeInChat: Duration = .seconds(15)

    static var startsInChat: Bool { startsByItself && !ProcessInfo.processInfo.isLowPowerModeEnabled }

    // In a bubble: `resting` hears whether the picture stands still, which it does again after `timeInChat`.
    static func playInChat(_ attachment: TimelineAttachment, resting: (Bool) -> Void, show: (PlatformImage) -> Void) async {
        guard attachment.isImage, attachment.mediaType != "image/jpeg", let file = attachment.localURL else { return }
        let frames = AnimatedImageFrames(file: file)
        guard await frames.count > 1, !Task.isCancelled else { return }
        resting(!startsInChat)
        await play(frames, upTo: timeInChat, while: { startsInChat }, show: { show(PlatformImage(cgImage: $0)) })
        if !Task.isCancelled { resting(true) }
    }
}

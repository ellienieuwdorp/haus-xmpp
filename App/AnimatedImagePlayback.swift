import Accessibility
import Foundation
import ImageIO
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// An animated image's frames, decoded one at a time at the size they show, so a chat of animations takes little more
// memory than one of photos.
actor AnimatedImageFrames {
    // A frame is composed at full size before it is reduced, so a huge canvas would keep a core busy and stays a still.
    static let maximumCanvas = 4_000_000
    static let maximumPixels = 1024

    private let file: URL
    private let maximumPixels: Int
    private lazy var source = open()

    init(file: URL, maximumPixels: Int = AnimatedImageFrames.maximumPixels) { self.file = file; self.maximumPixels = maximumPixels }

    // 0 for a still.
    var count: Int { source.map(CGImageSourceGetCount) ?? 0 }

    func frame(_ index: Int) -> (image: CGImage, delay: Duration)? {
        guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: maximumPixels] as CFDictionary) else { return nil }
        return (image, Self.delay(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]))
    }

    private func open() -> CGImageSource? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?, ["com.compuserve.gif", "public.png", "org.webmproject.webp"].contains(type),
              CGImageSourceGetCount(source) > 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width * height <= Self.maximumCanvas else { return nil }
        return source
    }

    // Browsers show a frame that asks for 10 ms or less for 100 ms, and files are made for that.
    static func delay(_ properties: [CFString: Any]) -> Duration {
        let keys = [(kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime),
                    (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime),
                    (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime)]
        let seconds = keys.lazy.compactMap { (properties[$0] as? [CFString: Any])?[$1] as? Double }.first ?? 0
        return .seconds(seconds > 0.011 ? seconds : 0.1)
    }
}

@MainActor enum AnimatedImagePlayback {
    // Then it rests on its first frame, so an open chat full of animations goes quiet.
    static let timeInChat: Duration = .seconds(15)

    static var startsByItself: Bool {
        #if os(iOS)
        let reducesMotion = UIAccessibility.isReduceMotionEnabled
        #else
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #endif
        return !reducesMotion && AccessibilitySettings.animatedImagesEnabled
    }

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

    // Loops until cancelled, until `condition` ends it, or to the end of the round in which `limit` passes.
    static func play(_ frames: AnimatedImageFrames, upTo limit: Duration? = nil, while condition: () -> Bool = { true },
                     show: (CGImage) -> Void) async {
        let count = await frames.count
        guard count > 1 else { return }
        let start = ContinuousClock.now
        var due = start, index = 0
        while condition(), let frame = await frames.frame(index) {
            try? await Task.sleep(until: due)
            // Also when cancelled just after the sleep ended: the view may show something else by now.
            if Task.isCancelled { return }
            show(frame.image)
            if index == 0, let limit, ContinuousClock.now - start >= limit { return }
            due = max(due, .now) + frame.delay
            index = (index + 1) % count
        }
    }
}

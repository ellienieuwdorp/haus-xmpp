import AVFoundation
import Foundation
import ImageIO
import MessagingCore
import os
#if os(iOS)
import UIKit
#else
import AppKit
#endif

extension AVURLAsset {
    // For a file without an extension; naming a type AVFoundation cannot play would stop one with the right extension.
    convenience init(url: URL, mediaType: String) {
        self.init(url: url, options: Self.isPlayableExtendedMIMEType(mediaType) ? [AVURLAssetOverrideMIMETypeKey: mediaType] : nil)
    }
}

// Bounded decoding: the thumbnail pass never inflates the full image.
enum AttachmentThumbnails {
    // NSCache is thread-safe; the annotation only tells the compiler so.
    nonisolated(unsafe) private static let cache = NSCache<NSString, PlatformImage>()

    // Synchronous, so a reconfigured cell never blanks an image it already showed.
    static func cached(for url: URL) -> PlatformImage? { cache.object(forKey: url.path as NSString) }

    static func image(for url: URL, mediaType: String, maxPixels: Int = 1024) async -> PlatformImage? {
        let key = url.path as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let image: PlatformImage? = await Task.detached(priority: .userInitiated) {
            if mediaType.hasPrefix("image/") {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                          kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                          kCGImageSourceThumbnailMaxPixelSize: maxPixels] as CFDictionary) else { return nil }
                return PlatformImage(cgImage: cg)
            }
            if mediaType.hasPrefix("video/") {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url, mediaType: mediaType))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: maxPixels, height: maxPixels)
                guard let cg = try? await generator.image(at: .zero).image else { return nil }
                return PlatformImage(cgImage: cg)
            }
            return nil
        }.value
        if let image { cache.setObject(image, forKey: key) }
        return image
    }

    // Kept under memory pressure, unlike the images: a bubble and its VoiceOver label read it only here.
    private static let durations = OSAllocatedUnfairLock<[String: TimeInterval]>(initialState: [:])

    static func cachedDuration(for url: URL) -> TimeInterval? { durations.withLock { $0[url.path] } }

    // Nil for a file without a readable, finite length.
    static func duration(for url: URL, mediaType: String) async -> TimeInterval? {
        if let hit = cachedDuration(for: url) { return hit }
        guard let time = try? await AVURLAsset(url: url, mediaType: mediaType).load(.duration),
              time.isNumeric, time.seconds.isFinite, time.seconds >= 0 else { return nil }
        let seconds = time.seconds
        durations.withLock { $0[url.path] = seconds }
        return seconds
    }

    // The decoder reads files, so the bytes pass through a temporary one.
    static func preview(of prepared: PreparedAttachment) async -> PlatformImage? {
        guard prepared.mediaType.hasPrefix("image/") || prepared.mediaType.hasPrefix("video/") else { return nil }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + (prepared.name as NSString).pathExtension)
        guard (try? prepared.data.write(to: url, options: .completeFileProtection)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }
        let image = await image(for: url, mediaType: prepared.mediaType, maxPixels: 240)
        cache.removeObject(forKey: url.path as NSString)
        return image
    }
}

// A video's length as players show it: "0:08", "12:34", "1:02:03", to the nearest second.
enum MediaDuration {
    static func label(_ seconds: TimeInterval) -> String {
        let total = seconds.isFinite ? Int(min(max(0, seconds.rounded()), Double(Int32.max))) : 0
        let (hours, minutes, rest) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    // VoiceOver's reading of the same length, such as "1 minute, 2 seconds".
    static func spokenLabel(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.zeroFormattingBehavior = .dropAll
        return formatter.string(from: seconds.isFinite ? max(0, seconds.rounded()) : 0) ?? ""
    }
}

import AVFoundation
import Foundation
import Photos

// Originals kept only in iCloud download on demand.
struct PhotoLibraryOriginal: LibraryOriginal {
    let asset: PHAsset

    func imageData() async throws -> Data {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        return try await withCheckedThrowingContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                if let data { continuation.resume(returning: data) } else { continuation.resume(throwing: AttachmentPreparer.Failure.unreadable) }
            }
        }
    }

    func video() async throws -> AVAsset {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        let video: LibraryVideo = try await withCheckedThrowingContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { video, _, _ in
                if let video { return continuation.resume(returning: LibraryVideo(asset: video)) }
                continuation.resume(throwing: AttachmentPreparer.Failure.unreadable)
            }
        }
        return video.asset
    }
}

// Photos hands the asset over on its own queue; nothing mutates it, and the transcoder only reads it.
private struct LibraryVideo: @unchecked Sendable { let asset: AVAsset }

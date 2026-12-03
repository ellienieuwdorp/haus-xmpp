import AVFoundation
import Foundation
import ImageIO
import MessagingCore
import Photos
import UniformTypeIdentifiers

// A tray item's original photo or video, kept while the item is in the tray so an edit starts from it rather than from
// the encoded copy. A file of its own sits in the sources folder under complete protection and is deleted when the
// tray drops the item or the last holder lets go, whichever comes first. A library pick is fetched again instead.
final class MediaSource: @unchecked Sendable {
    enum Kind: Sendable { case image, video }
    enum Origin {
        case file(URL)
        case library(PHAsset)
    }

    let kind: Kind
    let origin: Origin
    let name: String

    init(kind: Kind, origin: Origin, name: String) {
        self.kind = kind; self.origin = origin; self.name = name
    }

    deinit { discard() }

    var fileURL: URL? { if case .file(let url) = origin { url } else { nil } }

    func discard() {
        guard let fileURL else { return }
        // Already gone after an earlier discard; the temporary folder is emptied by the system anyway.
        try? FileManager.default.removeItem(at: fileURL)
    }

    static func kind(of type: UTType?) -> Kind? {
        guard let type else { return nil }
        return type.conforms(to: .image) ? .image : type.conforms(to: .movie) ? .video : nil
    }

    // Read only while it is prepared or edited.
    func imageData() async throws -> Data {
        switch origin {
        // A file of our own, so it never shrinks while mapped.
        case .file(let url): try Data(contentsOf: url, options: .alwaysMapped)
        case .library(let asset): try await PhotoLibrary.imageData(for: asset)
        }
    }

    func imageSource() async throws -> CGImageSource {
        guard let source = CGImageSourceCreateWithData(try await imageData() as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw AttachmentPreparer.Failure.unreadable
        }
        return source
    }

    func videoAsset() async throws -> AVAsset {
        switch origin {
        case .file(let url): AVURLAsset(url: url)
        case .library(let asset): try await PhotoLibrary.video(for: asset)
        }
    }
}

// The folder that holds tray originals. Whatever a previous run left behind is deleted the first time it is used.
struct MediaSourceStore: Sendable {
    let folder: URL

    static let shared: MediaSourceStore = {
        let store = MediaSourceStore(folder: FileManager.default.temporaryDirectory.appending(path: "ComposerSources", directoryHint: .isDirectory))
        // Absent on a clean start; anything left is in the temporary folder, which the system empties anyway.
        try? FileManager.default.removeItem(at: store.folder)
        return store
    }()

    func keep(_ data: Data, kind: MediaSource.Kind, name: String, fileExtension: String) throws -> MediaSource {
        let url = try newURL(fileExtension)
        try data.write(to: url, options: [.completeFileProtection])
        return MediaSource(kind: kind, origin: .file(url), name: name)
    }

    // A copy, so a file someone else keeps can change or go without touching the tray.
    func keep(copyOf file: URL, kind: MediaSource.Kind, name: String) throws -> MediaSource {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let url = try newURL(file.pathExtension)
        try FileManager.default.copyItem(at: file, to: url)
        protect(url)
        return MediaSource(kind: kind, origin: .file(url), name: name)
    }

    // Takes over a temporary file of the app's own, such as a camera recording.
    func adopt(_ file: URL, kind: MediaSource.Kind, name: String) throws -> MediaSource {
        let url = try newURL(file.pathExtension)
        try FileManager.default.moveItem(at: file, to: url)
        protect(url)
        return MediaSource(kind: kind, origin: .file(url), name: name)
    }

    private func newURL(_ fileExtension: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: UUID().uuidString + (fileExtension.isEmpty ? "" : "." + fileExtension))
    }

    private func protect(_ url: URL) {
        #if os(iOS)
        // The temporary folder already has protection until first unlock; this only tightens it.
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        #endif
    }
}

// Originals kept only in iCloud download on demand.
enum PhotoLibrary {
    static func imageData(for asset: PHAsset) async throws -> Data {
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

    static func video(for asset: PHAsset) async throws -> AVAsset {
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

extension AttachmentPreparer {
    // From the original each time, so an edit is encoded once. Slow-motion library videos arrive as compositions,
    // which the transcoder takes as they are.
    static func prepare(_ source: MediaSource, edit: MediaEdit?, limit: Int, still: Bool = false) async throws -> PreparedAttachment {
        switch source.kind {
        case .image:
            guard let image = edit?.image, !image.isOriginal else {
                return try prepareImage(try await source.imageData(), name: source.name, limit: limit, still: still || edit != nil)
            }
            let original = try await source.imageSource()
            guard let rendered = MediaEditRenderer.render(original, edit: image, maxPixels: maximumPixels) else { throw Failure.unreadable }
            return try prepareImage(rendered, name: source.name, limit: limit)
        case .video:
            return try await prepareVideo(try await source.videoAsset(), name: source.name, limit: limit, range: edit?.trim?.range)
        }
    }
}

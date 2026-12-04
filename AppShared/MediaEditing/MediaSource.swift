import AVFoundation
import Foundation
import ImageIO
import MessagingCore
import UniformTypeIdentifiers

// A picked original, kept so an edit starts from it rather than from the encoded copy. A file of its own sits in the
// sources folder under complete protection and is deleted when the tray drops the item or the last holder lets go,
// whichever comes first. A library pick is fetched again instead.
final class MediaSource: @unchecked Sendable {
    enum Kind: Sendable { case image, video, file }
    enum Origin {
        case file(URL)
        case library(any LibraryOriginal)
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
        // Gone after an earlier discard.
        try? FileManager.default.removeItem(at: fileURL)
    }

    static func kind(of type: UTType?) -> Kind? {
        guard let type else { return nil }
        return type.conforms(to: .image) ? .image : type.conforms(to: .movie) ? .video : nil
    }

    func imageData() async throws -> Data {
        switch origin {
        // A file of our own, so it never shrinks while mapped.
        case .file(let url): try Data(contentsOf: url, options: .alwaysMapped)
        case .library(let asset): try await asset.imageData()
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
        case .library(let asset): try await asset.video()
        }
    }
}

// A photo or video that stays where it is and is fetched when it is needed. The photo library is behind this, so an
// extension without access to it does not link against it.
protocol LibraryOriginal: Sendable {
    func imageData() async throws -> Data
    func video() async throws -> AVAsset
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

    func keep(copyOf file: URL, kind: MediaSource.Kind, name: String) throws -> MediaSource {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let url = try newURL(file.pathExtension)
        try FileManager.default.copyItem(at: file, to: url)
        protect(url)
        return MediaSource(kind: kind, origin: .file(url), name: name)
    }

    func adopt(_ file: URL, kind: MediaSource.Kind, name: String) throws -> MediaSource {
        let url = try newURL(file.pathExtension)
        try FileManager.default.moveItem(at: file, to: url)
        protect(url)
        return MediaSource(kind: kind, origin: .file(url), name: name)
    }

    // A photo or video a picker hands over, as a file, so a large clip never sits in memory.
    func keep(photo provider: NSItemProvider) async throws -> MediaSource {
        guard let item = await SharedItemIntake.load([provider]).items.first, let file = item.file else { throw AttachmentPreparer.Failure.unreadable }
        return try adopt(file, kind: item.kind == .video ? .video : .image, name: item.kind == .video ? "video" : "photo")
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
        case .file:
            guard let url = source.fileURL else { throw Failure.unreadable }
            return try await prepare(fileURL: url, name: source.name, type: UTType(filenameExtension: url.pathExtension), limit: limit)
        }
    }
}

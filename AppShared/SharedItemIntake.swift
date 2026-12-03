import Foundation
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct SharedItem: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable { case image, video, file, link, text }

    let id: UUID
    let kind: Kind
    // A copy in this process's temporary directory, owned by the intake; nil for links and text.
    let file: URL?
    let name: String
    let type: UTType?
    let text: String?
    let size: Int?

    var isFile: Bool { file != nil }
}

// Each file is copied once to our own temporary directory, never held in memory: the extension's memory budget is far
// below an app's.
enum SharedItemIntake {
    static let maximumFiles = 10

    // First match wins: movie, image (a Live Photo as its still), PDF, file by reference, web link, other file, text.
    // A web page's archive or property list beside its link is not a file anyone meant to send.
    static func kind(of registeredTypes: [String]) -> SharedItem.Kind? {
        let types = registeredTypes.compactMap(UTType.init)
        if types.contains(where: { $0.conforms(to: .movie) }) { return .video }
        if types.contains(where: { $0.conforms(to: .image) }) { return .image }
        if types.contains(where: { $0.conforms(to: .pdf) }) { return .file }
        if types.contains(where: { $0.conforms(to: .fileURL) }) { return .file }
        if types.contains(where: { $0.conforms(to: .url) }) { return .link }
        if types.contains(where: isFileType) { return .file }
        if types.contains(where: { $0.conforms(to: .plainText) || $0.conforms(to: .text) }) { return .text }
        return nil
    }

    private static func isFileType(_ type: UTType) -> Bool {
        type.conforms(to: .data) && !type.conforms(to: .url) && !type.conforms(to: .text) && type != .data
            && !type.conforms(to: .propertyList) && !type.conforms(to: .webArchive)
    }

    // A Live Photo's bundle is skipped for the plain image registered beside it.
    static func preferredType(for kind: SharedItem.Kind, registeredTypes: [String]) -> UTType? {
        let types = registeredTypes.compactMap(UTType.init)
        switch kind {
        case .video: return types.first { $0.conforms(to: .movie) }
        // An animation can come with a still of itself.
        case .image: return types.first { [.gif, .webP].contains($0) }
            ?? types.first { $0.conforms(to: .image) && !$0.conforms(to: .livePhoto) } ?? types.first { $0.conforms(to: .image) }
        case .file: return types.first(where: isFileType) ?? types.first { $0.conforms(to: .fileURL) }
        case .link: return .url
        case .text: return .plainText
        }
    }

    // Several extension items with a web link among them (Safari: the page plus its preview) share only the link.
    static func providers(of items: [NSExtensionItem]) -> [NSItemProvider] {
        let providers = items.flatMap { $0.attachments ?? [] }
        if items.count > 1, let link = providers.first(where: { kind(of: $0.registeredTypeIdentifiers) == .link }) { return [link] }
        return providers
    }

    struct Result: Sendable {
        var items: [SharedItem] = []
        var skipped = 0
        var unreadable = 0
    }

    static func load(_ providers: [NSItemProvider]) async -> Result {
        var result = Result()
        for provider in providers {
            guard let kind = kind(of: provider.registeredTypeIdentifiers) else { result.unreadable += 1; continue }
            let isFile = kind == .image || kind == .video || kind == .file
            if isFile, result.items.filter(\.isFile).count >= maximumFiles { result.skipped += 1; continue }
            if let item = await load(provider, as: kind) { result.items.append(item) } else { result.unreadable += 1 }
        }
        return result
    }

    private static func load(_ provider: NSItemProvider, as kind: SharedItem.Kind) async -> SharedItem? {
        let registered = provider.registeredTypeIdentifiers
        switch kind {
        case .link:
            guard let url = await object(URL.self, from: provider) else { return nil }
            return await link(url, suggestedName: provider.suggestedName)
        case .text:
            switch await text(from: provider) {
            case let .link(url): return await link(url, suggestedName: provider.suggestedName)
            case let .text(text) where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                return SharedItem(id: UUID(), kind: .text, file: nil, name: "Text", type: .plainText, text: text, size: nil)
            default: return nil
            }
        case .image, .video, .file:
            guard let type = preferredType(for: kind, registeredTypes: registered) else { return nil }
            if type.conforms(to: .fileURL) {
                guard let url = await object(URL.self, from: provider), url.isFileURL else { return nil }
                return await copiedFile(at: url, suggestedName: provider.suggestedName)
            }
            if let copy = await fileCopy(from: provider, type: type) {
                return item(kind: kind, file: copy, type: type, suggestedName: provider.suggestedName)
            }
            // A screenshot from the markup editor and some apps' images come only as an image object.
            if kind == .image, let copy = await imageObjectCopy(from: provider) {
                return item(kind: .image, file: copy, type: .jpeg, suggestedName: provider.suggestedName)
            }
            return nil
        }
    }

    // A file URL offered as a link is a file.
    private static func link(_ url: URL, suggestedName: String?) async -> SharedItem? {
        if url.isFileURL { return await copiedFile(at: url, suggestedName: suggestedName) }
        return SharedItem(id: UUID(), kind: .link, file: nil, name: url.host() ?? "Link", type: .url, text: url.absoluteString, size: nil)
    }

    private static func item(kind: SharedItem.Kind, file: URL, type: UTType, suggestedName: String?) -> SharedItem {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        let fallback = switch kind { case .image: "photo"; case .video: "video"; default: "file" }
        var name = suggestedName.flatMap { $0.isEmpty ? nil : $0 } ?? file.lastPathComponent
        if name.isEmpty { name = fallback }
        if (name as NSString).pathExtension.isEmpty, let ext = type.preferredFilenameExtension { name += "." + ext }
        return SharedItem(id: UUID(), kind: kind, file: file, name: Self.safeName(name), type: type, text: nil, size: size)
    }

    static func safeName(_ name: String) -> String {
        var cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        while cleaned.utf8.count > 255 { cleaned.removeFirst() }
        return cleaned.isEmpty ? "file" : cleaned
    }

    private enum TextOrLink: Sendable { case text(String), link(URL) }

    // Apps that share text differ: a string, an attributed string or UTF-8 bytes under the text type, or a URL object
    // (Google Maps), which goes as the link it is. The item is read first, since a string object may hide the URL.
    private static func text(from provider: NSItemProvider) async -> TextOrLink? {
        if let identifier = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .plainText) == true }) {
            let loaded: TextOrLink? = await withCheckedContinuation { continuation in
                provider.loadItem(forTypeIdentifier: identifier, options: nil) { item, _ in
                    let value: TextOrLink? = switch item {
                    case let url as URL: .link(url)
                    case let string as String: .text(string)
                    case let attributed as NSAttributedString: .text(attributed.string)
                    case let data as Data where data.count <= 1 << 20: String(data: data, encoding: .utf8).map(TextOrLink.text)
                    default: nil
                    }
                    continuation.resume(returning: value)
                }
            }
            if let loaded { return loaded }
        }
        return await object(String.self, from: provider).map(TextOrLink.text)
    }

    // Copied before the handler returns: the system deletes its own copy then.
    private static func fileCopy(from provider: NSItemProvider, type: UTType) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
                continuation.resume(returning: url.flatMap { try? copyToOwnFolder($0) })
            }
        }
    }

    // A Files-app reference is read through a file coordinator, inside its security scope.
    private static func copiedFile(at url: URL, suggestedName: String?) async -> SharedItem? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var copy: URL?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readable in
            copy = try? copyToOwnFolder(readable)
        }
        guard let copy else { return nil }
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        let kind: SharedItem.Kind = type.conforms(to: .movie) ? .video : type.conforms(to: .image) ? .image : .file
        return item(kind: kind, file: copy, type: type, suggestedName: suggestedName ?? url.lastPathComponent)
    }

    private static func imageObjectCopy(from provider: NSItemProvider) async -> URL? {
        #if os(iOS)
        guard provider.canLoadObject(ofClass: UIImage.self), let image = await object(UIImage.self, from: provider),
              let cgImage = image.cgImage else { return nil }
        #else
        guard provider.canLoadObject(ofClass: NSImage.self), let image = await object(NSImage.self, from: provider),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #endif
        guard let data = AttachmentPreparer.jpegData(cgImage, quality: AttachmentPreparer.jpegQuality) else { return nil }
        let folder = try? ownFolder()
        guard let url = folder?.appending(path: "photo.jpg"), (try? data.write(to: url)) != nil else { return nil }
        return url
    }

    private static func object<T: _ObjectiveCBridgeable & Sendable>(_ type: T.Type, from provider: NSItemProvider) async -> T?
    where T._ObjectiveCType: NSItemProviderReading {
        guard provider.canLoadObject(ofClass: type) else { return nil }
        return await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: type) { value, _ in continuation.resume(returning: value) }
        }
    }

    private static func object<T: NSItemProviderReading & NSObject>(_ type: T.Type, from provider: NSItemProvider) async -> T? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: type) { value, _ in
                nonisolated(unsafe) let value = value as? T
                continuation.resume(returning: value)
            }
        }
    }

    // One folder per item, so each keeps its own file name.
    static var root: URL { FileManager.default.temporaryDirectory.appending(path: "Shared", directoryHint: .isDirectory) }

    private static func ownFolder() throws -> URL {
        let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func copyToOwnFolder(_ url: URL) throws -> URL {
        let copy = try ownFolder().appending(path: url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }

    // Also called at launch, for a run that was killed.
    static func discardAll() { try? FileManager.default.removeItem(at: root) }
}

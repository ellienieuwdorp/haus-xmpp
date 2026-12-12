import AVFoundation
import Foundation
import ImageIO
import MessagingCore
import Synchronization
import UniformTypeIdentifiers

// A picked original, kept so an edit starts from it rather than from the encoded copy. A file of its own sits in the
// sources folder under complete protection and is deleted when the tray drops the item or the last holder lets go,
// whichever comes first, with the copy a WebM video is converted into. A library pick is fetched again instead.
final class MediaSource: @unchecked Sendable {
    enum Kind: Sendable { case image, video, file }
    enum Origin {
        case file(URL)
        case library(any LibraryOriginal)
    }

    // A WebM or Matroska video with no decoder here for its codecs: it goes as the file it is.
    struct SendsAsFile: Error {}

    let kind: Kind
    let origin: Origin
    let name: String
    private let conversion = Mutex(VideoConversion())

    // A file whose type gave no kind may still be Matroska, a type few systems declare.
    init(kind: Kind, origin: Origin, name: String) {
        let matroska = if kind == .file, case .file(let url) = origin { ConvertedVideo.isMatroska(url) } else { false }
        self.kind = matroska ? .video : kind; self.origin = origin; self.name = name
    }

    deinit { discard() }

    var fileURL: URL? { if case .file(let url) = origin { url } else { nil } }

    func discard() {
        let (copy, ended) = conversion.withLock { $0.discard() }
        for observer in ended { observer.finish() }
        if let copy {
            // Gone if the conversion was still writing it; it deletes what it wrote when cancelled.
            try? FileManager.default.removeItem(at: copy)
        }
        guard let fileURL else { return }
        // Gone after an earlier discard.
        try? FileManager.default.removeItem(at: fileURL)
    }

    var sendsAsFile: Bool { conversion.withLock { $0.sendsAsFile } }
    var converted: ConvertedVideo? { conversion.withLock { $0.converted } }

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

    // A WebM or Matroska original is converted once, on the first call, into a copy AVFoundation reads; `limit` sets
    // how much of a long one is converted. Throws `SendsAsFile` when it has no decoder here.
    func videoAsset(limit: Int) async throws -> AVAsset {
        switch origin {
        case .file(let url):
            guard ConvertedVideo.isMatroska(url) else { return AVURLAsset(url: url) }
            return AVURLAsset(url: try await convertedCopy(of: url, limit: limit).url)
        case .library(let asset): return try await asset.video()
        }
    }

    var convertsFirst: Bool {
        guard let fileURL, ConvertedVideo.isMatroska(fileURL) else { return false }
        return conversion.withLock { $0.converted == nil && !$0.sendsAsFile }
    }

    // `videoAsset`, with a conversion it waits for reported as Converting.
    func videoAssetReporting(limit: Int) async throws -> AVAsset {
        guard AttachmentStage.reporter != nil else { return try await videoAsset(limit: limit) }
        let progress = conversionProgress()
        let forwarding = Task { for await fraction in progress { AttachmentStage.converting(fraction) } }
        defer { forwarding.cancel() }
        return try await videoAsset(limit: limit)
    }

    // The fraction converted so far, while a conversion of this original runs or is still to start; ends with it.
    func conversionProgress() -> AsyncStream<Double> {
        let (stream, continuation) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        guard let url = fileURL, ConvertedVideo.isMatroska(url) else {
            continuation.finish()
            return stream
        }
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.conversion.withLock { $0.observers[id] = nil } }
        if !conversion.withLock({ $0.observe(id, continuation) }) { continuation.finish() }
        return stream
    }

    // Every caller awaits the one conversion. A cancelled caller leaves it; the conversion stops once no caller is left,
    // and the next call starts it again.
    private func convertedCopy(of url: URL, limit: Int) async throws -> ConvertedVideo {
        let attempt = UUID()
        let joined = try conversion.withLock { state throws -> VideoConversion.Joined in
            try state.join(attempt) {
                Task.detached(priority: .userInitiated) { [weak self] in
                    let result: Result<ConvertedVideo, any Error>
                    do {
                        result = .success(try await ConvertedVideo.make(from: url, limit: limit) { fraction in
                            self?.conversion.withLock { $0.report(fraction) }
                        })
                    } catch {
                        result = .failure(error)
                    }
                    let (unwanted, ended) = self.map { $0.conversion.withLock { $0.finish(attempt, result) } } ?? ((try? result.get())?.url, [])
                    for observer in ended { observer.finish() }
                    // A copy finished after its original was discarded, or after its callers left, is not kept.
                    if let unwanted { try? FileManager.default.removeItem(at: unwanted) }
                    return try result.get()
                }
            }
        }
        if case .done(let converted) = joined { return converted }
        guard case .waiting(let task, let waiter) = joined else { throw AttachmentPreparer.Failure.unreadable }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { [weak self] in
            self?.conversion.withLock { $0.leave(waiter) }?.cancel()
        }
    }
}

// One original's conversion: who waits for it, where it got to, and its copy once made.
struct VideoConversion: ~Copyable {
    enum Joined {
        case done(ConvertedVideo)
        case waiting(Task<ConvertedVideo, any Error>, UUID)
    }

    private var task: (attempt: UUID, task: Task<ConvertedVideo, any Error>)?
    private var waiters: Set<UUID> = []
    private(set) var converted: ConvertedVideo?
    private(set) var sendsAsFile = false
    private var discarded = false
    fileprivate var observers: [UUID: AsyncStream<Double>.Continuation] = [:]

    mutating func join(_ attempt: UUID, start: () -> Task<ConvertedVideo, any Error>) throws -> Joined {
        if let converted { return .done(converted) }
        if sendsAsFile { throw MediaSource.SendsAsFile() }
        guard !discarded else { throw CancellationError() }
        let running = task ?? (attempt, start())
        task = running
        let waiter = UUID()
        waiters.insert(waiter)
        return .waiting(running.task, waiter)
    }

    mutating func leave(_ waiter: UUID) -> Task<ConvertedVideo, any Error>? {
        guard waiters.remove(waiter) != nil, waiters.isEmpty else { return nil }
        defer { task = nil }
        return task?.task
    }

    func report(_ fraction: Double) {
        for observer in observers.values { observer.yield(fraction) }
    }

    // False once there is nothing left to observe. Observers end outside the lock: ending one takes it again.
    fileprivate mutating func observe(_ id: UUID, _ observer: AsyncStream<Double>.Continuation) -> Bool {
        guard converted == nil, !sendsAsFile, !discarded else { return false }
        observers[id] = observer
        return true
    }

    // Records how `attempt` ended; returns its copy when nobody can use it, and the observers that are done.
    mutating func finish(_ attempt: UUID, _ result: Result<ConvertedVideo, any Error>) -> (URL?, [AsyncStream<Double>.Continuation]) {
        guard task?.attempt == attempt, !discarded else { return ((try? result.get())?.url, []) }
        task = nil
        waiters.removeAll()
        switch result {
        case .success(let made): converted = made
        case .failure(is MediaSource.SendsAsFile): sendsAsFile = true
        // Cancelled or failed: a later call tries again, and observers stay for it.
        case .failure: return (nil, [])
        }
        return (nil, endObservers())
    }

    mutating func discard() -> (URL?, [AsyncStream<Double>.Continuation]) {
        discarded = true
        task?.task.cancel()
        task = nil
        return (converted?.url, endObservers())
    }

    private mutating func endObservers() -> [AsyncStream<Double>.Continuation] {
        defer { observers.removeAll() }
        return Array(observers.values)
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
        Self.protect(url)
        return MediaSource(kind: kind, origin: .file(url), name: name)
    }

    func adopt(_ file: URL, kind: MediaSource.Kind, name: String) throws -> MediaSource {
        let url = try newURL(file.pathExtension)
        try FileManager.default.moveItem(at: file, to: url)
        Self.protect(url)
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

    static func protect(_ url: URL) {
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
        AttachmentStage.checking()
        switch source.kind {
        case .image:
            guard let image = edit?.image, !image.isOriginal else {
                return try prepareImage(try await source.imageData(), name: source.name, limit: limit, still: still || edit != nil)
            }
            let original = try await source.imageSource()
            guard let rendered = MediaEditRenderer.render(original, edit: image, maxPixels: maximumPixels) else { throw Failure.unreadable }
            return try prepareImage(rendered, name: source.name, limit: limit)
        case .video:
            // A conversion still to run fills the first half of the bar: about as many frames as the encode.
            let converts = source.convertsFirst
            let asset: AVAsset
            do {
                asset = converts ? try await AttachmentStage.within(0...0.5) { try await source.videoAssetReporting(limit: limit) }
                    : try await source.videoAsset(limit: limit)
            } catch is MediaSource.SendsAsFile {
                guard let url = source.fileURL else { throw Failure.unreadable }
                return try prepareFile(url, name: source.name, type: UTType(filenameExtension: url.pathExtension), limit: limit)
            }
            if edit?.trim == nil, let converted = source.converted, converted.isCut {
                throw Failure.tooLong(seconds: try converted.offeredSeconds(limit: limit))
            }
            return try await AttachmentStage.within(converts ? 0.5...1 : 0...1) {
                try await prepareVideo(asset, name: source.name, limit: limit, range: edit?.trim?.range)
            }
        case .file:
            guard let url = source.fileURL else { throw Failure.unreadable }
            return try await prepare(fileURL: url, name: source.name, type: UTType(filenameExtension: url.pathExtension), limit: limit)
        }
    }
}

import AVFoundation
import Foundation
import ImageIO
import MessagingCore
import OMEMO
import os
import UniformTypeIdentifiers

extension PreparedAttachment {
    // Stills always go out as JPEG.
    var isAnimation: Bool { mediaType.hasPrefix("image/") && mediaType != "image/jpeg" }
}

// Shared with the share extensions, so nothing here holds a whole file on the heap that it can read from disk: images
// decode from their file, and a transcoded video or a plain file is memory-mapped, outside the extension's memory budget.
enum AttachmentPreparer {
    enum Failure: LocalizedError, Equatable {
        case tooLarge(limit: Int), unreadable
        case needsApp
        // Only the first `seconds` fit at an acceptable quality; of an animated image, `firstFrame`.
        case tooLong(seconds: Int)
        var errorDescription: String? {
            switch self {
            case .tooLarge(let limit):
                "This file is larger than the \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)) that can be sent from this account."
            case .unreadable: "This file could not be read."
            case .needsApp: "Open Haus to send this video."
            case .tooLong: "This video is too long to send at an acceptable quality."
            }
        }
    }

    // No time at all of an animated image: its first frame, sent as a photo.
    static let firstFrame = 0

    // What the too-long dialog offers, the same on every surface.
    struct Shortening: Identifiable, Equatable, Sendable {
        let id: UUID
        let seconds: Int
        init(id: UUID = UUID(), seconds: Int) { self.id = id; self.seconds = seconds }
        private var isStill: Bool { seconds == firstFrame }
        var title: String { isStill ? "Animation Too Large" : "Video Too Long" }
        var length: String { Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)) }
        var message: String {
            isStill ? "This animation is too large to send. Send a still photo instead?"
                : "This video is too long to send at an acceptable quality. Send the first \(length)?"
        }
        var confirmation: String { isStill ? "Send Photo" : "Send First \(length)" }
        var declined: String { isStill ? "Too large to send" : "Too long to send" }
    }

    static let maximumPixels = 2048
    static let jpegQuality = 0.85
    // Tried in order until one fits; each decodes afresh from the source, so no full-size image outlives its step.
    static let photoSteps: [(pixels: Int, quality: Double)] = [(maximumPixels, jpegQuality), (maximumPixels, 0.7), (1600, 0.7), (1280, 0.7), (1024, 0.6)]
    private static let log = Logger(subsystem: "haus.xmpp.ios", category: "attachments")

    static func prepare(fileURL: URL, name: String, type: UTType?, limit: Int, keepingFirst first: Int? = nil) async throws -> PreparedAttachment {
        AttachmentStage.checking()
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        let type = type ?? UTType(filenameExtension: fileURL.pathExtension) ?? .data
        if type.conforms(to: .image) {
            return try prepareImage(try mappedCopy(of: fileURL), name: name, limit: limit, still: first == firstFrame)
        }
        // Whatever type it came as: few systems declare one for Matroska.
        if ConvertedVideo.isMatroska(fileURL) {
            return try await prepareMatroska(fileURL, name: name, limit: limit, keepingFirst: first)
        }
        if type.conforms(to: .movie) { return try await prepareVideo(fileURL, name: name, limit: limit, keepingFirst: first) }
        return try prepareFile(fileURL, name: name, type: type, limit: limit)
    }

    static func prepareFile(_ fileURL: URL, name: String, type: UTType?, limit: Int) throws -> PreparedAttachment {
        if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > limit { throw Failure.tooLarge(limit: limit) }
        let data = try mappedCopy(of: fileURL)
        guard data.count <= limit else { throw Failure.tooLarge(limit: limit) }
        let type = type ?? UTType(filenameExtension: fileURL.pathExtension) ?? .data
        return PreparedAttachment(data: data, name: name, mediaType: type.preferredMIMEType ?? "application/octet-stream", width: nil, height: nil)
    }

    // Converted from a copy of our own, which goes with its converted copy once prepared.
    private static func prepareMatroska(_ fileURL: URL, name: String, limit: Int, keepingFirst first: Int?) async throws -> PreparedAttachment {
        let source = try MediaSourceStore.shared.keep(copyOf: fileURL, kind: .video, name: name)
        defer { source.discard() }
        return try await prepare(source, edit: first.map { .video(.first($0)) }, limit: limit)
    }

    // A copy of our own: a file someone else keeps (a file provider, another app) could shrink while mapped, which would
    // crash the reader. The copy is usually an APFS clone, and its name goes at once.
    private static func mappedCopy(of file: URL) throws -> Data {
        let copy = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.copyItem(at: file, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        return try Data(contentsOf: copy, options: .alwaysMapped)
    }

    // A "Send first m:ss" answer is the range from the start.
    static func firstSeconds(_ seconds: Int) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: CMTime(seconds: Double(seconds), preferredTimescale: 600))
    }

    // An animation goes out as it came, without its metadata, or as its first frame once the sender agreed to a still.
    static func prepareImage(_ data: Data, name: String, limit: Int, still: Bool) throws -> PreparedAttachment {
        if !still, let animation = AnimatedImageFile(data) { return try prepareAnimation(animation, name: name, limit: limit) }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { throw Failure.unreadable }
        return try prepareImage(source, name: name, limit: limit)
    }

    private static func prepareAnimation(_ animation: AnimatedImageFile, name: String, limit: Int) throws -> PreparedAttachment {
        guard animation.size <= limit else { throw Failure.tooLong(seconds: firstFrame) }
        let output = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        try animation.write(to: output)
        let base = (name as NSString).deletingPathExtension
        return PreparedAttachment(data: try mapped(output, limit: limit), name: (base.isEmpty ? "photo" : base) + "." + animation.format.rawValue,
                                  mediaType: animation.format.mediaType, width: animation.width, height: animation.height)
    }

    static func prepareImage(_ source: CGImageSource, name: String, limit: Int) throws -> PreparedAttachment {
        try prepareImage(name: name, limit: limit) { pixels in MediaEditRenderer.upright(source, maxPixels: pixels) }
    }

    // An image already decoded and upright, such as an edited photo, down the same ladder.
    static func prepareImage(_ image: CGImage, name: String, limit: Int) throws -> PreparedAttachment {
        try prepareImage(name: name, limit: limit) { pixels in scaled(image, toFit: pixels) }
    }

    private static func prepareImage(name: String, limit: Int, decode: (_ pixels: Int) -> CGImage?) throws -> PreparedAttachment {
        let base = (name as NSString).deletingPathExtension
        for step in photoSteps {
            guard let image = decode(step.pixels), let jpeg = jpegData(image, quality: step.quality) else { throw Failure.unreadable }
            guard jpeg.count <= limit else { continue }
            return PreparedAttachment(data: jpeg, name: (base.isEmpty ? "photo" : base) + ".jpg", mediaType: "image/jpeg",
                                      width: image.width, height: image.height)
        }
        throw Failure.tooLarge(limit: limit)
    }

    // ImageIO on both platforms; UIKit drawing is unreliable inside an extension.
    static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // At most `pixels` on the longer side; an image already that small comes back as it is.
    static func scaled(_ image: CGImage, toFit pixels: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        guard longest > pixels else { return image }
        let scale = Double(pixels) / Double(longest)
        let width = max(1, Int((Double(image.width) * scale).rounded())), height = max(1, Int((Double(image.height) * scale).rounded()))
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let space, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    static func prepareVideo(_ url: URL, name: String, limit: Int, keepingFirst first: Int? = nil) async throws -> PreparedAttachment {
        try await prepareVideo(AVURLAsset(url: url), name: name, limit: limit, range: first.map(firstSeconds))
    }

    // The first attempt's share of the encode's bar; a retry after an overshoot fills the rest.
    static let firstAttemptShare = 0.8

    // Takes any asset, as slow-motion library videos arrive as compositions. An overshoot gets one more try at a bitrate
    // scaled by the miss; the encoder's floor can still overshoot hard content, so a last miss offers the start that
    // fits at the rate it measured. A too-long answer counts from the start of `range`.
    static func prepareVideo(_ asset: AVAsset, name: String, limit: Int, range: CMTimeRange? = nil) async throws -> PreparedAttachment {
        let source = try await VideoTranscoder.source(of: asset, range: range)
        var plan: VideoSizePlan
        switch VideoSizePlan.plan(source, limit: limit) {
        case .encode(let planned): plan = planned
        case .tooLong(let seconds): throw Failure.tooLong(seconds: seconds)
        case .tooLarge: throw Failure.tooLarge(limit: limit)
        }
        let deadline = Duration.seconds(60) + .seconds(source.seconds * 2)
        for attempt in 1...2 {
            let output = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
            // The mapping keeps the bytes readable after the name is gone.
            defer { try? FileManager.default.removeItem(at: output) }
            do {
                try await AttachmentStage.within(attempt == 1 ? 0...firstAttemptShare : firstAttemptShare...1) {
                    try await VideoTranscoder.transcode(asset, plan: plan, range: range, to: output, deadline: deadline,
                                                        progress: AttachmentStage.reporter == nil ? nil : AttachmentStage.converting)
                }
            } catch is VideoTranscoder.TimedOut {
                throw Failure.unreadable
            }
            let size = (try? output.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            log.debug("""
                video attempt \(attempt): planned \(plan.plannedBytes) bytes at \(plan.width)x\(plan.height), \(plan.frameRate) fps; \
                wrote \(size) of \(limit)
                """)
            if size > 0, size <= limit {
                AttachmentStage.converting(1)
                let data = try mapped(output, limit: limit)
                return PreparedAttachment(data: data, name: (name as NSString).deletingPathExtension + ".mp4", mediaType: "video/mp4",
                                          width: plan.width, height: plan.height)
            }
            guard attempt == 1, size > 0, let retry = VideoSizePlan.retry(plan, source: source, limit: limit, actualBytes: size) else {
                let fitting = VideoSizePlan.longestSeconds(measuredBytes: size, plannedSeconds: plan.seconds, limit: limit, currentSeconds: source.seconds)
                if let fitting { throw Failure.tooLong(seconds: fitting) }
                break
            }
            plan = retry
        }
        throw Failure.tooLarge(limit: limit)
    }

    private static func mapped(_ url: URL, limit: Int) throws -> Data {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > limit { throw Failure.tooLarge(limit: limit) }
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        guard data.count <= limit else { throw Failure.tooLarge(limit: limit) }
        return data
    }
}

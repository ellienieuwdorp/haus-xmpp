import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import MessageStore
import MessagingCore
import UniformTypeIdentifiers
import XMPPProtocol

extension DemoSamples {
    // Debug builds only. The evening before the morning's messages, so those still fill the screen when the chat opens.
    // Each file sits in the cache under its hash, as a received or sent one would; one that cannot be made is left out.
    static func mediaMessages(files: AttachmentFiles?, morning: Date) async throws -> [StoredMessage] {
        #if DEBUG
        guard !forScreenshots else { return [] }
        func message(_ id: String, outgoing: Bool, _ body: String, at hour: Int, _ minute: Int, file: StoredAttachment? = nil) -> StoredMessage {
            StoredMessage(id: id, accountID: account, chatID: alex, senderID: outgoing ? account : alex, body: body,
                          sentAt: day(-1, hour, minute, from: morning), isOutgoing: outgoing, wireID: id, attachment: file)
        }
        func cached(_ data: Data?, _ name: String, _ type: String, size: (Int, Int)?, for id: String, outgoing: Bool = false) throws -> StoredAttachment? {
            guard let data, !data.isEmpty, let files else { return nil }
            let file = StoredAttachment(name: name, mediaType: type, size: data.count, width: size?.0, height: size?.1, hash: Data.sha256(data).hexString,
                                        secret: Data([0]), url: outgoing ? "https://upload.example.org/" + name : nil, uploadState: outgoing ? .uploaded : nil)
            try files.write(data, to: files.cacheURL(file, messageID: id))
            return file
        }
        async let sunset = DemoMedia.clipMP4(.sunset, width: 360, height: 640, seconds: 6)
        async let ferry = DemoMedia.clipMP4(.ferry, width: 640, height: 360, seconds: 4)
        let pier = try cached(DemoMedia.pierPhotoJPEG(), "pier.jpg", "image/jpeg", size: (900, 1200), for: "sample-alex-pier")
        let timetable = try cached(DemoMedia.timetablePDF(), "ferry-timetable.pdf", "application/pdf", size: nil, for: "sample-alex-timetable")
        let sunsetFile = try cached(await sunset, "sunset.mp4", "video/mp4", size: (360, 640), for: "sample-alex-sunset")
        let ferryFile = try cached(await ferry, "ferry.mp4", "video/mp4", size: (640, 360), for: "sample-alex-ferry", outgoing: true)
        let moves = ProcessInfo.processInfo.arguments.contains("-demo-animation")
        let waves = try cached(moves ? DemoMedia.animationGIF() : nil, "waves.gif", "image/gif", size: (240, 320), for: "sample-alex-waves")
        return [
            pier.map { message("sample-alex-pier", outgoing: false, "The pier at golden hour", at: 18, 2, file: $0) },
            sunsetFile.map { message("sample-alex-sunset", outgoing: false, "Wait for the sun to touch the water 🌅", at: 18, 4, file: $0) },
            ferryFile.map { message("sample-alex-ferry", outgoing: true, "", at: 18, 9, file: $0) },
            timetable.map { message("sample-alex-timetable", outgoing: false, "", at: 18, 12, file: $0) },
            message("sample-alex-ferry-link", outgoing: false, "It’s online too: https://example.org/ferry/timetable", at: 18, 13),
            message("sample-alex-evening", outgoing: true, "Perfect, saving these for the weekend.", at: 18, 20),
            waves.map { message("sample-alex-waves", outgoing: false, "", at: 18, 22, file: $0) },
        ].compactMap { $0 } + (try await albumMessages(files: files, morning: morning))
        #else
        return []
        #endif
    }

    // Debug builds only: the sample group's first message, and with `-demo-group-media` a captionless photo from another
    // member below it, so a group's sender name shows above a photo bubble.
    static func writeGroupMessages(to store: MessageStore, files: AttachmentFiles?, room: String, morning: Date) async throws {
        #if DEBUG
        try await store.insertMessage(StoredMessage(id: "sample-group-1", accountID: account, chatID: room, senderID: room + "/Alex",
                                                    body: "Who’s bringing the map?", sentAt: morning.addingTimeInterval(-600), isOutgoing: false))
        guard ProcessInfo.processInfo.arguments.contains("-demo-group-media"), let files, let data = DemoArt.lakePhotoJPEG() else { return }
        let id = "sample-group-photo"
        let file = StoredAttachment(name: "lake.jpg", mediaType: "image/jpeg", size: data.count, width: 1200, height: 600,
                                    hash: Data.sha256(data).hexString, secret: Data([0]))
        try files.write(data, to: files.cacheURL(file, messageID: id))
        try await store.insertMessage(StoredMessage(id: id, accountID: account, chatID: room, senderID: room + "/Maya", body: "",
                                                    sentAt: morning.addingTimeInterval(-540), isOutgoing: false, wireID: id, attachment: file))
        #endif
    }
}

#if DEBUG
// The sample chat's photo, clips and document, drawn when the samples load, so none ships and nothing is fetched.
// Drawings use a y-down canvas of their own pixel size.
enum DemoMedia {
    enum Scene { case ferry, sunset }

    static func pierPhotoJPEG() -> Data? {
        let (width, height) = (900, 1200)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.translateBy(x: 0, y: CGFloat(height)); c.scaleBy(x: 1, y: -1)
        let horizon = 560.0
        gradient(c, [(0.36, 0.50, 0.78), (0.93, 0.66, 0.58), (1, 0.84, 0.58)], from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: horizon))
        c.setFillColor(color(1, 0.95, 0.80)); c.fillEllipse(in: CGRect(x: 520, y: horizon - 120, width: 110, height: 110))
        gradient(c, [(0.96, 0.74, 0.60), (0.30, 0.36, 0.58)], from: CGPoint(x: 0, y: horizon), to: CGPoint(x: 0, y: Double(height)),
                 clip: CGRect(x: 0, y: horizon, width: Double(width), height: Double(height) - horizon))
        c.setStrokeColor(color(1, 0.92, 0.76, 0.5)); c.setLineCap(.round)
        for row in 0..<18 {
            let y = horizon + 14 + Double(row * row) * 1.9, span = 40 + Double(row) * 9
            c.setLineWidth(2 + Double(row) * 0.3)
            c.move(to: CGPoint(x: 575 - span, y: y)); c.addLine(to: CGPoint(x: 575 + span, y: y)); c.strokePath()
        }
        let wood = color(0.22, 0.17, 0.24)
        c.setFillColor(wood)
        c.move(to: CGPoint(x: 300, y: horizon + 6)); c.addLine(to: CGPoint(x: 330, y: horizon + 6))
        c.addLine(to: CGPoint(x: 520, y: Double(height))); c.addLine(to: CGPoint(x: -120, y: Double(height))); c.closePath(); c.fillPath()
        for step in 0..<9 {
            let t = Double(step) / 8, y = horizon + 10 + (Double(height) - horizon) * t * t
            let left = 300 - 420 * t * t, right = 330 + 190 * t * t, post = 4 + 26 * t * t
            c.fill(CGRect(x: left - post, y: y - post * 3, width: post, height: post * 3.4))
            c.fill(CGRect(x: right, y: y - post * 3, width: post, height: post * 3.4))
        }
        return c.makeImage().flatMap { LinkPreviewImaging.encode($0, type: .jpeg, quality: 0.85) }
    }

    // H.264 in MP4. Nil when no encoder starts, which a simulator can refuse.
    static func clipMP4(_ scene: Scene, width: Int, height: Int, seconds: Int, frameRate: Int = 15) async -> Data? {
        let url = FileManager.default.temporaryDirectory.appending(path: "demo-clip-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let clip = try? DemoClip(url: url, scene: scene, width: width, height: height, frames: seconds * frameRate, rate: frameRate),
              await clip.write() else { return nil }
        return try? Data(contentsOf: url)
    }

    static let animationFrames = 12

    // Ten frames a second.
    static func animationGIF() -> Data? {
        let data = NSMutableData(), (width, height) = (240, 320)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let file = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, animationFrames, nil) else { return nil }
        c.translateBy(x: 0, y: CGFloat(height)); c.scaleBy(x: 1, y: -1)
        let timing = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
        for frame in 0 ..< animationFrames {
            draw(.sunset, in: c, width: Double(width), height: Double(height), progress: Double(frame) / Double(animationFrames))
            guard let image = c.makeImage() else { return nil }
            CGImageDestinationAddImage(file, image, timing)
        }
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }

    // A one-page timetable.
    static func timetablePDF() -> Data? {
        let data = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 420, height: 595)
        guard let consumer = CGDataConsumer(data: data as CFMutableData), let c = CGContext(consumer: consumer, mediaBox: &page, nil) else { return nil }
        c.beginPDFPage(nil)
        c.setFillColor(color(0.16, 0.42, 0.56)); c.fill(CGRect(x: 0, y: 515, width: 420, height: 80))
        text(c, "Lake Ferry", font: font(26, bold: true), at: CGPoint(x: 32, y: 548), color: color(1, 1, 1))
        text(c, "Saturday timetable", font: font(13), at: CGPoint(x: 32, y: 528), color: color(1, 1, 1, 0.85))
        let rows = [("Jetty", "Island", "Boathouse"), ("09:10", "09:35", "09:50"), ("11:40", "12:05", "12:20"), ("14:10", "14:35", "14:50"),
                    ("16:40", "17:05", "17:20"), ("19:10", "19:35", "19:50")]
        for (index, row) in rows.enumerated() {
            let y = 470 - Double(index) * 40
            if index > 0, index.isMultiple(of: 2) { c.setFillColor(color(0.93, 0.96, 0.98)); c.fill(CGRect(x: 24, y: y - 14, width: 372, height: 40)) }
            for (column, cell) in [row.0, row.1, row.2].enumerated() {
                text(c, cell, font: font(15, bold: index == 0), at: CGPoint(x: 40 + Double(column) * 125, y: y), color: color(0.12, 0.16, 0.22))
            }
        }
        text(c, "Bikes ride free. The last boat waits for the 19:30 train.", font: font(11), at: CGPoint(x: 32, y: 60),
             color: color(0.35, 0.40, 0.46))
        c.endPDFPage()
        c.closePDF()
        return data as Data
    }

    fileprivate static func draw(_ scene: Scene, in c: CGContext, width: Double, height: Double, progress t: Double) {
        switch scene {
        case .ferry:
            let horizon = height * 0.55
            gradient(c, [(0.52, 0.72, 0.92), (0.86, 0.92, 0.97)], from: .zero, to: CGPoint(x: 0, y: horizon))
            c.setFillColor(color(0.20, 0.46, 0.62)); c.fill(CGRect(x: 0, y: horizon, width: width, height: height - horizon))
            c.setFillColor(color(0.36, 0.52, 0.42))
            c.fillEllipse(in: CGRect(x: width * 0.55, y: horizon - 40, width: width * 0.6, height: 80))
            c.setStrokeColor(color(1, 1, 1, 0.45)); c.setLineWidth(3); c.setLineCap(.round)
            for row in 0..<6 {
                let y = horizon + 20 + Double(row) * 28, shift = (t * 160 + Double(row) * 53).truncatingRemainder(dividingBy: 160)
                for x in stride(from: -160 + shift, to: width, by: 160) { c.move(to: CGPoint(x: x, y: y)); c.addLine(to: CGPoint(x: x + 50, y: y)) }
                c.strokePath()
            }
            let x = -140 + (width + 180) * t, deck = horizon + 10
            c.setFillColor(color(0.95, 0.95, 0.93)); c.fill(CGRect(x: x + 30, y: deck - 46, width: 70, height: 26))
            c.setFillColor(color(0.85, 0.30, 0.26)); c.fill(CGRect(x: x + 50, y: deck - 66, width: 14, height: 22))
            c.setFillColor(color(0.18, 0.22, 0.30))
            c.move(to: CGPoint(x: x, y: deck - 20)); c.addLine(to: CGPoint(x: x + 140, y: deck - 20))
            c.addLine(to: CGPoint(x: x + 120, y: deck + 6)); c.addLine(to: CGPoint(x: x + 14, y: deck + 6)); c.closePath(); c.fillPath()
        case .sunset:
            let horizon = height * 0.62
            gradient(c, [(0.30 + 0.2 * t, 0.36, 0.70 - 0.2 * t), (1, 0.62 - 0.2 * t, 0.42)], from: .zero, to: CGPoint(x: 0, y: horizon))
            let sun = 70.0, y = height * 0.25 + (horizon - height * 0.25) * t
            c.setFillColor(color(1, 0.88 - 0.2 * t, 0.62)); c.fillEllipse(in: CGRect(x: width / 2 - sun / 2, y: y - sun / 2, width: sun, height: sun))
            gradient(c, [(0.90, 0.56, 0.48), (0.18, 0.20, 0.36)], from: CGPoint(x: 0, y: horizon), to: CGPoint(x: 0, y: height),
                     clip: CGRect(x: 0, y: horizon, width: width, height: height - horizon))
            c.setStrokeColor(color(1, 0.86, 0.62, 0.6 * (1 - t) + 0.2)); c.setLineCap(.round)
            for row in 0..<12 {
                let span = 24 + Double(row) * 7, shimmer = sin(t * 12 + Double(row)) * 6
                c.setLineWidth(2 + Double(row) * 0.2)
                c.move(to: CGPoint(x: width / 2 - span + shimmer, y: horizon + 8 + Double(row) * 18))
                c.addLine(to: CGPoint(x: width / 2 + span + shimmer, y: horizon + 8 + Double(row) * 18)); c.strokePath()
            }
            c.setStrokeColor(color(0.16, 0.14, 0.22)); c.setLineWidth(2.5)
            for (bx, by) in [(60.0, 150.0), (100, 176), (250, 130)] {
                let x = bx + t * 90, flap = sin(t * 40 + bx) * 4
                c.move(to: CGPoint(x: x - 10, y: by - flap)); c.addQuadCurve(to: CGPoint(x: x, y: by), control: CGPoint(x: x - 5, y: by - 6))
                c.addQuadCurve(to: CGPoint(x: x + 10, y: by - flap), control: CGPoint(x: x + 5, y: by - 6)); c.strokePath()
            }
        }
    }

    private static func font(_ size: CGFloat, bold: Bool = false) -> CTFont {
        CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
    }

    private static func text(_ c: CGContext, _ string: String, font: CTFont, at point: CGPoint, color: CGColor) {
        let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font,
                                                         NSAttributedString.Key(kCTForegroundColorAttributeName as String): color]
        c.textPosition = point
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes)), c)
    }

    fileprivate static func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }

    private static func gradient(_ c: CGContext, _ stops: [(Double, Double, Double)], from start: CGPoint, to end: CGPoint, clip: CGRect? = nil) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: stops.map { color($0.0, $0.1, $0.2) } as CFArray,
                                        locations: nil) else { return }
        c.saveGState()
        if let clip { c.clip(to: clip) }
        c.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        c.restoreGState()
    }
}

// Driven only from its own serial queue once writing starts.
private final class DemoClip: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let queue = DispatchQueue(label: "demo.clip")
    private let scene: DemoMedia.Scene
    private let width: Int, height: Int, frames: Int, rate: Int
    private var index = 0

    init(url: URL, scene: DemoMedia.Scene, width: Int, height: Int, frames: Int, rate: Int) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 500_000],
        ])
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        self.scene = scene; self.width = width; self.height = height; self.frames = frames; self.rate = rate
    }

    func write() async -> Bool {
        // A writer that cannot start ignores the session, and appending to it would raise.
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) { [self] in
                while input.isReadyForMoreMediaData {
                    let time = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(rate))
                    guard index < frames, let buffer = frame(), adaptor.append(buffer, withPresentationTime: time) else {
                        input.markAsFinished()
                        done.resume()
                        return
                    }
                    index += 1
                }
            }
        }
        await writer.finishWriting()
        return writer.status == .completed && index == frames
    }

    private func frame() -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let buffer = made,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height)); context.scaleBy(x: 1, y: -1)
        DemoMedia.draw(scene, in: context, width: Double(width), height: Double(height), progress: Double(index) / Double(max(1, frames - 1)))
        return buffer
    }
}
#endif

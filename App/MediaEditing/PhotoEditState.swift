import CoreGraphics
import Foundation
import ImageIO
import MessagingCore
import Observation

// One photo editing session on either platform: the turn and crop with their undo steps, and what the stage shows.
// The drawing is the platform's own (PencilKit on the iPhone, an ink canvas on the Mac); it hands back an upright
// rendering for the crop stage and a rendering over the crop for the edit.
@MainActor @Observable final class PhotoEditState {
    // Large enough to crop on any screen, small enough that a session holds one bounded decode.
    nonisolated static let displayPixels = 2048

    // Upright, at display size.
    let image: CGImage
    let originalSize: CGSize
    private(set) var quarterTurns: Int
    private(set) var crop: CGRect
    // The drawing over the upright image, shown while cropping.
    var drawingPreview: CGImage? { didSet { renderTurned() } }
    private(set) var turned: CGImage?
    private var history: [(turns: Int, crop: CGRect)] = []

    var size: CGSize { CGSize(width: image.width, height: image.height) }
    var turnedSize: CGSize { ImageEdit.turnedSize(size, quarterTurns: quarterTurns) }
    var canUndo: Bool { !history.isEmpty }
    var isFullFrame: Bool { quarterTurns == 0 && crop == ImageEdit.fullFrame }
    var current: ImageEdit { ImageEdit(quarterTurns: quarterTurns, crop: crop) }

    // The crop of the turned display image, for drawing on.
    var cropped: CGImage? { MediaEditRenderer.render(image, edit: current, maxPixels: .max) }

    // The drawing's pixel size: the crop of the original, no larger than what is sent.
    var overlaySize: CGSize {
        let crop = current.pixelRect(in: ImageEdit.turnedSize(originalSize, quarterTurns: quarterTurns))
        let scale = min(1, Double(AttachmentPreparer.maximumPixels) / max(crop.width, crop.height))
        return CGSize(width: max(1, (crop.width * scale).rounded()), height: max(1, (crop.height * scale).rounded()))
    }

    init(image: CGImage, originalSize: CGSize, edit: ImageEdit?) {
        self.image = image
        self.originalSize = originalSize
        quarterTurns = edit?.quarterTurns ?? 0
        crop = edit?.crop ?? ImageEdit.fullFrame
        renderTurned()
    }

    static func load(_ source: MediaSource, edit: ImageEdit?) async throws -> PhotoEditState {
        let decoded = try await decode(source)
        return PhotoEditState(image: decoded.image, originalSize: decoded.size, edit: edit)
    }

    private nonisolated static func decode(_ source: MediaSource) async throws -> (image: CGImage, size: CGSize) {
        let images = try await source.imageSource()
        guard let size = MediaEditRenderer.uprightSize(of: images),
              let image = MediaEditRenderer.upright(images, maxPixels: min(displayPixels, Int(max(size.width, size.height)))) else {
            throw AttachmentPreparer.Failure.unreadable
        }
        return (image, size)
    }

    func rotate() {
        record()
        var edit = current
        edit.rotateClockwise()
        quarterTurns = edit.quarterTurns
        crop = edit.crop
        renderTurned()
    }

    func reset() {
        guard !isFullFrame else { return }
        record()
        let turnedBefore = quarterTurns
        quarterTurns = 0
        crop = ImageEdit.fullFrame
        if turnedBefore != 0 { renderTurned() }
    }

    // `before` is the crop when the gesture began, so one drag is one undo step.
    func setCrop(_ rect: CGRect, from before: CGRect? = nil) {
        if let before, before != rect { history.append((quarterTurns, before)) }
        crop = rect
    }

    func undo() {
        guard let last = history.popLast() else { return }
        let turnsChanged = last.turns != quarterTurns
        quarterTurns = last.turns
        crop = last.crop
        if turnsChanged { renderTurned() }
    }

    func edit(drawing: CGImage?, strokes: ImageEdit.Strokes?) -> ImageEdit {
        ImageEdit(quarterTurns: quarterTurns, crop: crop, drawing: drawing, strokes: strokes)
    }

    private func record() { history.append((quarterTurns, crop)) }

    private func renderTurned() {
        let composite = drawingPreview.flatMap { MediaEditRenderer.render(image, edit: ImageEdit(drawing: $0), maxPixels: .max) } ?? image
        turned = MediaEditRenderer.render(composite, edit: ImageEdit(quarterTurns: quarterTurns), maxPixels: .max)
    }
}

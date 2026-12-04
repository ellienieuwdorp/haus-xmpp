import CoreGraphics
import Foundation
import ImageIO
import MessagingCore
import Observation

// `current` changes many times a second while a dial turns, so it is not observed. The stage hears about it through
// `stageChanged`, and the toolbars observe only the few values that enable their buttons.
@MainActor @Observable final class PhotoEditState {
    nonisolated static let displayPixels = MediaEditRenderer.isExtension ? 1536 : 2048

    let image: CGImage
    let originalSize: CGSize
    @ObservationIgnored private(set) var current: ImageEdit
    private(set) var isUncut = true
    private(set) var canUndo = false
    private(set) var isLandscape = false
    private(set) var angle = 0.0
    // The drawing over the upright image, shown while cropping.
    @ObservationIgnored var drawingPreview: CGImage? { didSet { stageChanged?(false) } }
    @ObservationIgnored var stageChanged: ((_ animated: Bool) -> Void)?
    @ObservationIgnored private var history: [ImageEdit] = []
    // The crop before the dial turned the picture, so turning back gives back what the angle cut off.
    @ObservationIgnored private var level: ImageEdit

    var size: CGSize { CGSize(width: image.width, height: image.height) }
    var geometry: CropGeometry { CropGeometry(current, upright: size) }

    var cropped: CGImage? { MediaEditRenderer.render(image, edit: current, maxPixels: .max) }

    // The drawing's pixel size: the crop of the original, no larger than what is sent.
    var overlaySize: CGSize {
        let crop = current.pixelRect(in: ImageEdit.turnedSize(originalSize, quarterTurns: current.quarterTurns))
        let scale = min(1, Double(AttachmentPreparer.maximumPixels) / max(crop.width, crop.height))
        return CGSize(width: max(1, (crop.width * scale).rounded()), height: max(1, (crop.height * scale).rounded()))
    }

    init(image: CGImage, originalSize: CGSize, edit: ImageEdit?) {
        self.image = image
        self.originalSize = originalSize
        var shape = edit ?? ImageEdit()
        shape.drawing = nil
        shape.strokes = nil
        current = shape
        level = shape
        publish()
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

    func rotate() { both { $0.rotateCounterclockwise() } }
    func mirror() { both { $0.mirror() } }

    func reset() {
        guard !current.isUncut else { return }
        both { $0 = ImageEdit() }
    }

    // Nil for the picture's own shape.
    func shape(_ ratio: CGFloat?) {
        let geometry = geometry
        crop(geometry.shaped(ratio ?? geometry.picture.width / geometry.picture.height))
    }

    func crop(_ geometry: CropGeometry) {
        guard geometry != self.geometry else { return }
        record()
        current.crop = geometry.normalized
        level = current
        changed(animated: true)
    }

    // One undo step for a whole turn of the dial, so `record` comes first.
    func straighten(to degrees: Double) {
        let turned = CropGeometry(level, upright: size).straightened(to: degrees)
        current.straighten = turned.angle
        current.crop = turned.normalized
        changed(animated: false)
    }

    func record() {
        history.append(current)
        if !canUndo { canUndo = true }
    }

    func undo() {
        guard let last = history.popLast() else { return }
        restore(last)
        canUndo = !history.isEmpty
    }

    func restore(_ edit: ImageEdit) {
        current = edit
        level = edit
        changed(animated: true)
    }

    func edit(drawing: CGImage?, strokes: ImageEdit.Strokes?) -> ImageEdit {
        var edit = current
        edit.drawing = drawing
        edit.strokes = strokes
        return edit
    }

    private func both(_ change: (inout ImageEdit) -> Void) {
        record()
        change(&current)
        change(&level)
        changed(animated: true)
    }

    private func changed(animated: Bool) {
        publish()
        stageChanged?(animated)
    }

    private func publish() {
        if isUncut != current.isUncut { isUncut = current.isUncut }
        if angle != current.straighten { angle = current.straighten }
        let picture = geometry.picture, landscape = picture.width > picture.height
        if isLandscape != landscape { isLandscape = landscape }
    }
}

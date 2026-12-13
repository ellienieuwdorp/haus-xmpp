import CoreGraphics
import ImageIO
import MessagingCore
import UniformTypeIdentifiers
import XCTest
@testable import HausXMPP

// Small images in flat quadrants, so each probe reads one colour whatever the JPEG encoder does at the edges.
final class MediaEditTests: XCTestCase {
    private enum Quadrant: CaseIterable { case topLeft, topRight, bottomLeft, bottomRight }
    private static let colours: [Quadrant: (UInt8, UInt8, UInt8)] = [
        .topLeft: (255, 0, 0), .topRight: (0, 255, 0), .bottomLeft: (0, 0, 255), .bottomRight: (255, 255, 255),
    ]
    private let folder = FileManager.default.temporaryDirectory.appending(path: "media-edit-\(UUID())", directoryHint: .isDirectory)

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    // Stored 80 by 40 with an EXIF orientation; the edit's crop is in the picture as it is shown, never as stored.
    func testACropTakesThatPartOfTheUprightPictureForEveryOrientation() throws {
        // Which stored quadrant ends up at the top left once each orientation is applied.
        let topLeft: [UInt32: Quadrant] = [1: .topLeft, 2: .topRight, 3: .bottomRight, 4: .bottomLeft,
                                           5: .topLeft, 6: .bottomLeft, 7: .bottomRight, 8: .topRight]
        for (orientation, expected) in topLeft {
            let source = try XCTUnwrap(Self.quadrants(width: 80, height: 40, orientation: orientation))
            let upright = try XCTUnwrap(MediaEditRenderer.uprightSize(of: source))
            XCTAssertEqual(upright, orientation >= 5 ? CGSize(width: 40, height: 80) : CGSize(width: 80, height: 40), "orientation \(orientation)")
            let edit = ImageEdit(crop: CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
            let image = try XCTUnwrap(MediaEditRenderer.render(source, edit: edit, maxPixels: 2048))
            XCTAssertEqual(CGSize(width: image.width, height: image.height), CGSize(width: upright.width / 2, height: upright.height / 2))
            assertColour(image, x: image.width / 2, y: image.height / 2, is: expected, "orientation \(orientation)")
        }
    }

    func testQuarterTurnsSwapTheSidesAndTurnThePicture() throws {
        let source = try XCTUnwrap(Self.quadrants(width: 80, height: 40, orientation: 1))
        let topLeft: [Int: Quadrant] = [0: .topLeft, 1: .bottomLeft, 2: .bottomRight, 3: .topRight]
        for (turns, expected) in topLeft {
            let whole = try XCTUnwrap(MediaEditRenderer.render(source, edit: ImageEdit(quarterTurns: turns), maxPixels: 2048))
            XCTAssertEqual([whole.width, whole.height], turns % 2 == 0 ? [80, 40] : [40, 80], "\(turns) turns")
            assertColour(whole, x: 4, y: 4, is: expected, "\(turns) turns")
            assertColour(whole, x: whole.width - 4, y: whole.height - 4, is: topLeft[(turns + 2) % 4] ?? .topLeft, "\(turns) turns, opposite corner")
        }
    }

    // Turning moves the crop with the picture, so the same part stays selected.
    func testRotatingKeepsTheSamePartSelected() throws {
        let source = try XCTUnwrap(Self.quadrants(width: 80, height: 40, orientation: 1))
        var edit = ImageEdit(crop: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
        for turn in 1...4 {
            edit.rotateClockwise()
            let image = try XCTUnwrap(MediaEditRenderer.render(source, edit: edit, maxPixels: 2048))
            XCTAssertEqual([image.width, image.height], turn % 2 == 0 ? [40, 20] : [20, 40])
            assertColour(image, x: image.width / 2, y: image.height / 2, is: .bottomRight, "after \(turn) turns")
        }
        XCTAssertEqual(edit.crop, CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
        XCTAssertEqual(edit.quarterTurns, 0)
    }

    // The drawing covers the crop exactly, whatever pixel size it was drawn at.
    func testTheDrawingLandsOnTheCroppedPicture() throws {
        let source = try XCTUnwrap(Self.quadrants(width: 80, height: 40, orientation: 1))
        let drawing = try XCTUnwrap(Self.marker(width: 100, height: 100))
        let edit = ImageEdit(crop: CGRect(x: 0.5, y: 0, width: 0.5, height: 1), drawing: drawing)
        let image = try XCTUnwrap(MediaEditRenderer.render(source, edit: edit, maxPixels: 2048))
        XCTAssertEqual([image.width, image.height], [40, 40])
        assertColour(image, x: 5, y: 5, is: (0, 0, 0), "the marker's top-left quarter is black")
        assertColour(image, x: 30, y: 10, is: .topRight, "the picture shows where the drawing is clear")
        assertColour(image, x: 30, y: 30, is: .bottomRight)
    }

    func testTheDrawingsMappingMatchesTheRenderer() {
        let edit = ImageEdit(quarterTurns: 1, crop: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
        let map = edit.uprightToCrop(upright: CGSize(width: 80, height: 40), canvas: CGSize(width: 200, height: 400))
        // Turned clockwise the picture is 40 by 80; the crop is its top-right quarter, the upright picture's top-left.
        XCTAssertEqual(CGPoint(x: 0, y: 0).applying(map), CGPoint(x: 200, y: 0))
        XCTAssertEqual(CGPoint(x: 40, y: 20).applying(map), CGPoint(x: 0, y: 400))
    }

    func testAnEditedPhotoStillStepsDownUntilItFits() async throws {
        let store = MediaSourceStore(folder: folder)
        let photo = try XCTUnwrap(noisyJPEG(width: 2600, height: 400))
        let source = try store.keep(photo, kind: .image, name: "IMG_2.HEIC", fileExtension: "jpg")
        let edit = MediaEdit.image(ImageEdit(quarterTurns: 1, crop: CGRect(x: 0, y: 0, width: 0.9, height: 0.9)))
        let full = try await AttachmentPreparer.prepare(source, edit: edit, limit: .max)
        XCTAssertEqual(full.height, 2048, "turned, the crop is taller than wide and capped at the longest side")
        XCTAssertEqual(Double(try XCTUnwrap(full.width)), 400 * 0.9 / (2600 * 0.9) * 2048, accuracy: 2)
        let squeezed = try await AttachmentPreparer.prepare(source, edit: edit, limit: full.data.count / 2)
        XCTAssertLessThanOrEqual(squeezed.data.count, full.data.count / 2)
        XCTAssertLessThan(try XCTUnwrap(squeezed.height), 2048)
        XCTAssertEqual(squeezed.name, "IMG_2.jpg")
    }

    // Mirroring flips what the crop shows and keeps the same part of the picture.
    func testMirroringFlipsWhatTheCropShows() throws {
        let source = try XCTUnwrap(Self.quadrants(width: 80, height: 40, orientation: 1))
        var edit = ImageEdit(crop: CGRect(x: 0, y: 0, width: 0.75, height: 1))
        edit.mirror()
        let image = try XCTUnwrap(MediaEditRenderer.render(source, edit: edit, maxPixels: 2048))
        XCTAssertEqual([image.width, image.height], [60, 40])
        assertColour(image, x: 4, y: 4, is: .topRight, "the cut-off half is now on the left")
        assertColour(image, x: 56, y: 36, is: .bottomLeft)
        edit.mirror()
        XCTAssertEqual(edit, ImageEdit(crop: CGRect(x: 0, y: 0, width: 0.75, height: 1)))
    }

    // What the drawing's mapping says is under a point of the crop is what the renderer puts there, whatever the edit.
    func testTheRendererAndTheDrawingsMappingAgreeOnATurnedPicture() throws {
        let size = CGSize(width: 80, height: 40)
        let source = try XCTUnwrap(Self.quadrants(width: 80, height: 40, orientation: 1))
        for (turns, mirrored) in [(0, false), (1, false), (3, true), (2, true)] {
            var edit = ImageEdit(quarterTurns: turns, mirrored: mirrored, straighten: 20)
            edit.crop = CropGeometry(edit, upright: size).clamped().normalized
            let image = try XCTUnwrap(MediaEditRenderer.render(source, edit: edit, maxPixels: 2048))
            let map = edit.uprightToCrop(upright: size, canvas: CGSize(width: image.width, height: image.height))
            for (quadrant, upright) in [(Quadrant.topLeft, CGPoint(x: 33, y: 13)), (.topRight, CGPoint(x: 47, y: 13)),
                                        (.bottomLeft, CGPoint(x: 33, y: 27)), (.bottomRight, CGPoint(x: 47, y: 27))] {
                let point = upright.applying(map)
                assertColour(image, x: Int(point.x), y: Int(point.y), is: quadrant, "\(turns) turns, mirrored \(mirrored)")
            }
        }
    }

    func testCropEdgesStopAtThePictureAndTheSmallestSize() {
        let whole = CropGeometry(ImageEdit(), upright: CGSize(width: 100, height: 200))
        let cut = whole.resized(.topLeading, by: CGSize(width: 30, height: 50), smallest: 10)
        XCTAssertEqual(cut.normalized, CGRect(x: 0.3, y: 0.25, width: 0.7, height: 0.75))
        XCTAssertEqual(cut.resized(.topLeading, by: CGSize(width: -90, height: -90), smallest: 10), whole, "no further than the picture")
        XCTAssertEqual(whole.resized(.trailing, by: CGSize(width: -500, height: 0), smallest: 10).size, CGSize(width: 10, height: 200))
    }

    // Straightening keeps the crop inside the turned picture and gives back what it cut off.
    @MainActor func testStraighteningNeverShowsOutsideThePictureAndTurnsBack() throws {
        let image = try XCTUnwrap(Self.marker(width: 200, height: 100))
        let state = PhotoEditState(image: image, originalSize: CGSize(width: 200, height: 100), edit: nil)
        state.crop(state.geometry.resized(.leading, by: CGSize(width: 40, height: 0), smallest: 10))
        let before = state.current
        for degrees in stride(from: -45.0, through: 45, by: 7.5) {
            state.straighten(to: degrees)
            let crop = state.geometry
            for (x, y) in [(-0.5, -0.5), (0.5, -0.5), (-0.5, 0.5), (0.5, 0.5)] {
                let corner = crop.point(crop.size.width * x, crop.size.height * y)
                XCTAssertTrue(CGRect(x: -0.01, y: -0.01, width: 200.02, height: 100.02).contains(corner), "\(corner) at \(degrees) degrees")
            }
        }
        state.straighten(to: 0)
        XCTAssertEqual(state.current, before)
    }

    // The frame moves by exactly what the finger moves, in every step of a drag and from wherever in the handle it began.
    @MainActor func testADraggedCornerStaysUnderTheFinger() throws {
        let image = try XCTUnwrap(Self.marker(width: 400, height: 400))
        let state = PhotoEditState(image: image, originalSize: CGSize(width: 400, height: 400), edit: nil)
        let stage = CropStage(state: state)
        stage.layout(bounds: CGRect(x: 0, y: 0, width: 300, height: 500), rest: CGRect(x: 20, y: 100, width: 200, height: 200))
        let start = CGPoint(x: 26, y: 93)
        stage.begin([start], reach: 30)
        for step in 1...40 {
            let moved = CGFloat(step) * 1.5
            XCTAssertFalse(stage.move([CGPoint(x: start.x + moved, y: start.y + moved / 2)]))
            XCTAssertEqual(stage.layer.shownFrame.minX, 20 + moved, accuracy: 0.001)
            XCTAssertEqual(stage.layer.shownFrame.minY, 100 + moved / 2, accuracy: 0.001)
            XCTAssertEqual(stage.layer.shownFrame.maxX, 220, accuracy: 0.001, "the opposite edges stay")
        }
        XCTAssertFalse(state.canUndo, "the edit changes once, when the drag ends")
        XCTAssertTrue(stage.move([CGPoint(x: start.x - 50, y: start.y)]), "held back at the picture's edge")
        stage.move([CGPoint(x: start.x + 60, y: start.y + 30)])
        stage.end()
        XCTAssertEqual(state.current.crop.minX, 0.3, accuracy: 0.001)
        XCTAssertEqual(state.current.crop.minY, 0.15, accuracy: 0.001)
    }

    // "Send first m:ss" is the range from zero.
    func testKeepingTheFirstSecondsCutsFromTheStart() {
        XCTAssertEqual(VideoTrim.first(1).range, AttachmentPreparer.firstSeconds(1))
        XCTAssertEqual(VideoTrim(start: 2, end: 9).keepingFirst(3), VideoTrim(start: 2, end: 5))
    }

    // MARK: Helpers

    private func assertColour(_ image: CGImage, x: Int, y: Int, is quadrant: Quadrant, _ message: String = "",
                              file: StaticString = #filePath, line: UInt = #line) {
        assertColour(image, x: x, y: y, is: Self.colours[quadrant] ?? (0, 0, 0), message, file: file, line: line)
    }

    private func assertColour(_ image: CGImage, x: Int, y: Int, is expected: (UInt8, UInt8, UInt8), _ message: String = "",
                              file: StaticString = #filePath, line: UInt = #line) {
        guard let pixel = Self.pixel(image, x: x, y: y) else { return XCTFail("no pixel at \(x), \(y)", file: file, line: line) }
        let close = [(pixel.0, expected.0), (pixel.1, expected.1), (pixel.2, expected.2)].allSatisfy { abs(Int($0) - Int($1)) <= 40 }
        XCTAssertTrue(close, "\(message): \(pixel) at \(x), \(y), expected \(expected)", file: file, line: line)
    }

    private static func pixel(_ image: CGImage, x: Int, y: Int) -> (UInt8, UInt8, UInt8)? {
        var bytes = [UInt8](repeating: 0, count: 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // The context is y-up; `y` counts from the top.
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return (bytes[0], bytes[1], bytes[2])
    }

    private static func quadrants(width: Int, height: Int, orientation: UInt32) -> CGImageSource? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        for quadrant in Quadrant.allCases {
            let (r, g, b) = colours[quadrant] ?? (0, 0, 0)
            context.setFillColor(CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1))
            let left = quadrant == .topLeft || quadrant == .bottomLeft, top = quadrant == .topLeft || quadrant == .topRight
            // y-up: the top half is the upper one.
            context.fill(CGRect(x: left ? 0 : width / 2, y: top ? height / 2 : 0, width: width / 2, height: height / 2))
        }
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let properties = [kCGImageDestinationLossyCompressionQuality: 1, kCGImagePropertyOrientation: orientation] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return CGImageSourceCreateWithData(data as CFData, nil)
    }

    // Clear, with an opaque black top-left quarter.
    private static func marker(width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: height / 2, width: width / 2, height: height / 2))
        return context.makeImage()
    }
}

func noisyJPEG(width: Int, height: Int) -> Data? {
    guard let provider = CGDataProvider(data: Data(noiseBytes(width * height * 4)) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
    return AttachmentPreparer.jpegData(image, quality: 1)
}

// A fixed xorshift sequence: fast enough for megabytes in a Debug build, and the same photo every run.
private func noiseBytes(_ count: Int) -> [UInt8] {
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    var bytes = [UInt8](repeating: 0, count: count)
    bytes.withUnsafeMutableBytes { raw in
        let words = raw.bindMemory(to: UInt64.self)
        for index in words.indices {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            words[index] = state
        }
    }
    return bytes
}

import UIKit
import XCTest
@testable import HausXMPP

@MainActor
final class MediaGalleryZoomTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 400, height: 800)
    private var centre: CGPoint { CGPoint(x: screen.midX, y: screen.midY) }

    // Where a point of the page lands under a transform about the screen's centre, as UIKit applies it.
    private func moved(_ point: CGPoint, by transform: CGAffineTransform) -> CGPoint {
        let offset = CGPoint(x: point.x - centre.x, y: point.y - centre.y).applying(transform)
        return CGPoint(x: centre.x + offset.x, y: centre.y + offset.y)
    }

    func testTheItemShrinksAboutTheFingerSoThePointUnderItStaysUnderIt() {
        let anchor = CGPoint(x: 90, y: 600)
        for translation in [CGPoint(x: 0, y: 150), CGPoint(x: -120, y: 60), CGPoint(x: 80, y: -40)] {
            let scale = 1 - (1 - MediaGalleryZoom.smallestScale) * MediaGalleryZoom.progress(translation, in: screen)
            let transform = MediaGalleryZoom.transform(translation: translation, scale: scale, anchor: anchor, centre: centre)
            let landed = moved(anchor, by: transform)
            XCTAssertEqual(landed.x, anchor.x + translation.x, accuracy: 0.001, "\(translation)")
            XCTAssertEqual(landed.y, anchor.y + translation.y, accuracy: 0.001, "\(translation)")
            XCTAssertLessThan(scale, 1, "any direction shrinks it: \(translation)")
        }
        XCTAssertEqual(MediaGalleryZoom.progress(.zero, in: screen), 0)
        XCTAssertEqual(MediaGalleryZoom.progress(CGPoint(x: 0, y: 400), in: screen), 1, "half the screen is all the way")
        XCTAssertEqual(MediaGalleryZoom.progress(CGPoint(x: 0, y: 2_000), in: screen), 1)
    }

    func testADragClosesPastTheDistanceOrOnAFlickDownAndOtherwiseSpringsBack() {
        XCTAssertFalse(MediaGalleryZoom.closes(translation: CGPoint(x: 0, y: 80), velocity: .zero), "a short drag springs back")
        XCTAssertTrue(MediaGalleryZoom.closes(translation: CGPoint(x: 0, y: 140), velocity: .zero))
        XCTAssertTrue(MediaGalleryZoom.closes(translation: CGPoint(x: 40, y: 30), velocity: CGPoint(x: 0, y: 1_200)), "a flick")
        XCTAssertFalse(MediaGalleryZoom.closes(translation: CGPoint(x: 0, y: 140), velocity: CGPoint(x: 0, y: -900)), "thrown back up")
        XCTAssertFalse(MediaGalleryZoom.closes(translation: CGPoint(x: 0, y: -200), velocity: .zero), "dragged up")
    }

    // The bubble and the overview grid draw their item aspect-fill: the item lands covering the source, centre on centre,
    // so no band of the source's background shows beside it.
    func testClosingCoversTheSourceAsAspectFillDrawsItAndCarriesTheReleaseSpeed() throws {
        let view = UIView(frame: screen)
        let drawn = CGRect(x: 0, y: 250, width: 400, height: 300)
        let bubble = CGRect(x: 180, y: 480, width: 200, height: 260)
        let cell = CGRect(x: 10, y: 100, width: 120, height: 120)
        for target in [bubble, cell] {
            let shrunk = try XCTUnwrap(MediaGalleryZoom.transform(from: drawn, to: target, in: view))
            let landed = MediaGalleryZoom.apply(shrunk, to: drawn, about: centre)
            XCTAssertEqual(landed.midX, target.midX, accuracy: 0.001, "\(target)")
            XCTAssertEqual(landed.midY, target.midY, accuracy: 0.001, "\(target)")
            XCTAssertTrue(landed.insetBy(dx: -0.001, dy: -0.001).contains(target), "it covers the source: \(landed) over \(target)")
            XCTAssertTrue(abs(landed.width - target.width) < 0.001 || abs(landed.height - target.height) < 0.001,
                          "and no more than covers it: \(landed) over \(target)")
            XCTAssertEqual(landed.width / landed.height, drawn.width / drawn.height, accuracy: 0.001, "the photo keeps its shape")
        }
        XCTAssertNil(MediaGalleryZoom.transform(from: drawn, to: nil, in: view), "no source on screen: it fades instead")

        let shrunk = try XCTUnwrap(MediaGalleryZoom.transform(from: drawn, to: bubble, in: view))
        let start = CGAffineTransform(translationX: 0, y: 100)
        let way = hypot(shrunk.tx - start.tx, shrunk.ty - start.ty)
        let toward = CGPoint(x: (shrunk.tx - start.tx) / way * 900, y: (shrunk.ty - start.ty) / way * 900)
        XCTAssertEqual(MediaGalleryZoom.relativeVelocity(toward, from: start, to: shrunk, in: view), 900 / way, accuracy: 0.001)
        XCTAssertEqual(MediaGalleryZoom.relativeVelocity(CGPoint(x: -toward.x, y: -toward.y), from: start, to: shrunk, in: view), 0,
                       "a release away from the source starts the spring at rest")
    }

    // The bubble rounds its corners and clips the media in it: the item is cut to the part of the media rect the bubble
    // shows, rounded only where a bubble corner falls on it.
    func testTheItemIsCutToTheSourcesVisibleRoundedShape() throws {
        typealias Corners = MediaGalleryZoom.Corners
        let bubble = CGRect(x: 180, y: 300, width: 200, height: 320)
        let rounded = MediaGalleryZoom.Clip(frame: bubble, corners: Corners(topLeft: 20, topRight: 20, bottomLeft: 20, bottomRight: 6))
        let alone = CGRect(x: bubble.minX, y: bubble.minY, width: bubble.width, height: bubble.height)
        let aboveText = CGRect(x: bubble.minX, y: bubble.minY, width: bubble.width, height: 240)
        let belowQuote = CGRect(x: bubble.minX, y: bubble.minY + 60, width: bubble.width, height: 260)
        let expected: [(CGRect, Corners)] = [
            (alone, rounded.corners),
            (aboveText, Corners(topLeft: 20, topRight: 20)),
            (belowQuote, Corners(bottomLeft: 20, bottomRight: 6)),
        ]
        for (media, corners) in expected {
            let landing = try XCTUnwrap(MediaGalleryZoom.landing(frame: media, clips: [MediaGalleryZoom.Clip(frame: media), rounded]))
            XCTAssertEqual(landing.visible, media)
            XCTAssertEqual(landing.frame, media)
            XCTAssertEqual(landing.corners, corners, "\(media)")
        }

        let list = MediaGalleryZoom.Clip(frame: CGRect(x: 0, y: 340, width: 400, height: 460))
        let scrolled = try XCTUnwrap(MediaGalleryZoom.landing(frame: alone, clips: [rounded, list]))
        XCTAssertEqual(scrolled.frame, alone, "the item still covers the whole media rect")
        XCTAssertEqual(scrolled.visible, CGRect(x: bubble.minX, y: 340, width: bubble.width, height: bubble.maxY - 340), "cut where the list clips it")
        XCTAssertEqual(scrolled.corners, Corners(bottomLeft: 20, bottomRight: 6), "the list's square edge has no corner")

        let cell = CGRect(x: 10, y: 100, width: 120, height: 120)
        XCTAssertEqual(try XCTUnwrap(MediaGalleryZoom.landing(frame: cell, clips: [])).corners, .square, "a grid cell is square")
        let pill = MediaGalleryZoom.Clip(frame: cell, corners: Corners(topLeft: 90, topRight: 90, bottomLeft: 90, bottomRight: 90))
        XCTAssertEqual(try XCTUnwrap(MediaGalleryZoom.landing(frame: cell, clips: [pill])).corners.topLeft, 60, "at most half the side")
        XCTAssertNil(MediaGalleryZoom.landing(frame: cell, clips: [list]), "scrolled out of sight: it fades instead")
    }
}

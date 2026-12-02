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

    func testClosingPutsTheDrawnItemOnItsSourceAndCarriesTheReleaseSpeed() throws {
        let view = UIView(frame: screen)
        let drawn = CGRect(x: 0, y: 200, width: 400, height: 400)
        let bubble = CGRect(x: 220, y: 500, width: 160, height: 160)
        let shrunk = try XCTUnwrap(MediaGalleryZoom.transform(from: drawn, to: bubble, in: view))
        let corner = moved(CGPoint(x: drawn.minX, y: drawn.minY), by: shrunk)
        XCTAssertEqual(corner.x, bubble.minX, accuracy: 0.001)
        XCTAssertEqual(corner.y, bubble.minY, accuracy: 0.001)
        XCTAssertNil(MediaGalleryZoom.transform(from: drawn, to: nil, in: view), "no source on screen: it fades instead")

        let start = CGAffineTransform(translationX: 0, y: 100)
        let way = hypot(shrunk.tx - start.tx, shrunk.ty - start.ty)
        let toward = CGPoint(x: (shrunk.tx - start.tx) / way * 900, y: (shrunk.ty - start.ty) / way * 900)
        XCTAssertEqual(MediaGalleryZoom.relativeVelocity(toward, from: start, to: shrunk, in: view), 900 / way, accuracy: 0.001)
        XCTAssertEqual(MediaGalleryZoom.relativeVelocity(CGPoint(x: -toward.x, y: -toward.y), from: start, to: shrunk, in: view), 0,
                       "a release away from the source starts the spring at rest")
    }
}

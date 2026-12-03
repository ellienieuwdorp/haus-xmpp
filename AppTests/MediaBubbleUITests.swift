import XCTest

// Review captures of photos and videos in their bubbles, in light and dark: Alex's sample photo, captioned photo,
// captioned video and captionless sent video, and a group member's photo under their name. Geometry is
// `TimelineCellSemanticsTests`' concern, so routine runs skip this.
final class MediaBubbleUITests: XCTestCase {
    @MainActor func testPhotosAndVideosFillTheirBubbles() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HAUS_UI_CAPTURES"] == "1", "Captures only")
        continueAfterFailure = false
        for mode in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments = ["-demo", "-demo-group", "-demo-group-media", "-appearanceMode", mode]
            app.isolateMessageStorage()
            app.launch()
            let alex = app.staticTexts["Alex"]
            // The first launch after an install encodes the sample clips while the simulator warms up.
            XCTAssertTrue(alex.waitForExistence(timeout: 30))
            alex.tap()
            let timeline = app.collectionViews["conversation.timeline"]
            XCTAssertTrue(timeline.waitForExistence(timeout: 5))

            func show(_ element: XCUIElement, _ name: String) {
                for _ in 0..<8 where !(element.exists && element.isHittable && element.frame.minY > 120) { timeline.swipeDown(velocity: 600) }
                XCTAssertTrue(element.exists, name)
                capture(app, "\(name), \(mode)", settle: 1)
            }
            func message(_ type: XCUIElement.ElementType, containing text: String) -> XCUIElement {
                app.descendants(matching: type).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            }
            show(message(.image, containing: "boathouse.jpg"), "Captionless photo")
            show(message(.image, containing: "ferry.mp4"), "Captionless video")
            show(message(.textView, containing: "Wait for the sun"), "Captioned video")
            show(message(.textView, containing: "The pier at golden hour"), "Captioned photo")

            app.returnToChats()
            let room = app.buttons["chat.trail@rooms.preview.local"]
            XCTAssertTrue(room.waitForExistence(timeout: 5))
            room.tap()
            XCTAssertTrue(message(.image, containing: "lake.jpg").waitForExistence(timeout: 5))
            capture(app, "Group photo, \(mode)", settle: 1)
            app.terminate()
        }
    }
}

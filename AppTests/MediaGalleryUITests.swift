import XCTest

// Alex's sample chat holds, oldest first, the captioned pier photo, the captioned sunset clip, the ferry clip we sent
// and the morning's photo: the gallery pages through all four from any of them.
final class MediaGalleryUITests: XCTestCase {
    @MainActor private func openAlex(appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-appearanceMode", appearance]
        app.isolateMessageStorage()
        app.launch()
        XCTAssertTrue(app.staticTexts["Alex"].waitForExistence(timeout: 15))
        app.staticTexts["Alex"].tap()
        XCTAssertTrue(app.collectionViews["conversation.timeline"].waitForExistence(timeout: 5))
        return app
    }

    @MainActor private func pierCaption(in app: XCUIApplication) -> XCUIElement {
        app.textViews.containing(NSPredicate(format: "value == %@", "The pier at golden hour")).firstMatch
    }

    // The evening's media sit above the morning's messages.
    @MainActor private func openPier(in app: XCUIApplication) {
        let timeline = app.collectionViews["conversation.timeline"]
        let caption = pierCaption(in: app)
        for _ in 0..<8 where !(caption.exists && caption.isHittable && caption.frame.minY > timeline.frame.minY + 300) {
            let upper = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            upper.press(forDuration: 0.05, thenDragTo: upper.withOffset(CGVector(dx: 0, dy: 320)), withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(caption.isHittable, "the pier photo's bubble is on screen")
        // The photo sits above its caption in the bubble.
        caption.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: -80)).tap()
        XCTAssertTrue(app.buttons["mediaGallery.close"].waitForExistence(timeout: 5), "the gallery opened")
    }

    // The page on screen: its neighbours may be loaded beside it.
    @MainActor private func shownPage(in app: XCUIApplication) -> XCUIElement? {
        let screen = app.frame
        let pages = app.descendants(matching: .any).matching(identifier: "mediaGallery.page").allElementsBoundByIndex
        return pages.first { $0.exists && $0.frame.contains(CGPoint(x: screen.midX, y: screen.midY)) }
    }

    @MainActor private func expectPage(_ kind: String, _ position: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let shown = NSPredicate { _, _ in
            guard let label = self.shownPage(in: app)?.label else { return false }
            return label.hasPrefix(kind) && label.contains(position)
        }
        let result = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: shown, object: nil)], timeout: 5)
        XCTAssertEqual(result, .completed, "\(kind), \(position); shown: \(shownPage(in: app)?.label ?? "none")", file: file, line: line)
    }

    // The current item's tile sits at the strip's centre, with the others on a 44-point pitch beside it.
    @MainActor private func tapTile(_ offset: Int, in app: XCUIApplication) {
        let strip = app.descendants(matching: .any)["mediaGallery.strip"]
        let widened: CGFloat = offset == 0 ? 0 : (offset > 0 ? 7 : -7)
        strip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: CGFloat(offset) * 44 + widened, dy: 0)).tap()
    }

    // From the first item to the third and back, as the strip's value follows.
    @MainActor private func pageByStrip(in app: XCUIApplication) {
        let strip = app.descendants(matching: .any)["mediaGallery.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 5), "the strip of the chat's media")
        XCTAssertEqual(strip.value as? String, "1 of 4")
        tapTile(2, in: app)
        expectPage("Video", "3 of 4", in: app)
        XCTAssertEqual(strip.value as? String, "3 of 4", "the strip follows the page")
        capture(app, "gallery-strip-light", settle: 1)
        tapTile(-2, in: app)
        expectPage("Photo", "1 of 4", in: app)
    }

    @MainActor private func drag(_ app: XCUIApplication, by distance: CGFloat, velocity: XCUIGestureVelocity, hold: TimeInterval) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)), withVelocity: velocity, thenHoldForDuration: hold)
    }

    @MainActor func testTheGalleryPagesThroughTheChatsMediaAndASwipeDownClosesIt() {
        continueAfterFailure = false
        let app = openAlex(appearance: "light")
        openPier(in: app)
        expectPage("Photo", "1 of 4", in: app)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "The pier at golden hour")).firstMatch.exists, "the caption")
        capture(app, "gallery-light", settle: 1)

        XCTContext.runActivity(named: "Swiping left shows the newer item, right the older one") { _ in
            shownPage(in: app)?.swipeLeft()
            expectPage("Video", "2 of 4", in: app)
            XCTAssertTrue(app.buttons["mediaGallery.playPause"].waitForExistence(timeout: 5), "a video's controls")
            shownPage(in: app)?.swipeLeft()
            expectPage("Video", "3 of 4", in: app)
            shownPage(in: app)?.swipeRight()
            expectPage("Video", "2 of 4", in: app)
            shownPage(in: app)?.swipeRight()
            expectPage("Photo", "1 of 4", in: app)
        }

        XCTContext.runActivity(named: "A tap on a strip thumbnail pages to its item") { _ in pageByStrip(in: app) }

        XCTContext.runActivity(named: "A tap hides the controls and another brings them back") { _ in
            shownPage(in: app)?.tap()
            let close = app.buttons["mediaGallery.close"]
            XCTAssertTrue(close.waitForNonExistence(timeout: 3) || !close.isHittable, "a tap hides the controls")
            let strip = app.descendants(matching: .any)["mediaGallery.strip"]
            XCTAssertFalse(strip.exists && strip.isHittable, "the strip hides with them")
            shownPage(in: app)?.tap()
            XCTAssertTrue(close.waitForExistence(timeout: 3))
        }

        XCTContext.runActivity(named: "A short drag springs back") { _ in
            drag(app, by: 90, velocity: .slow, hold: 0.4)
            XCTAssertTrue(app.buttons["mediaGallery.close"].waitForExistence(timeout: 3))
            expectPage("Photo", "1 of 4", in: app)
        }

        XCTContext.runActivity(named: "A long drag closes into the timeline") { _ in
            drag(app, by: 420, velocity: .slow, hold: 0.2)
            XCTAssertTrue(app.buttons["mediaGallery.close"].waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.collectionViews["conversation.timeline"].isHittable)
            XCTAssertTrue(pierCaption(in: app).isHittable, "the chat stayed where it was, so the photo went back into its bubble")
        }

        XCTContext.runActivity(named: "A flick closes it too") { _ in
            openPier(in: app)
            drag(app, by: 140, velocity: .fast, hold: 0)
            XCTAssertTrue(app.buttons["mediaGallery.close"].waitForNonExistence(timeout: 5))
        }

        // Escape typed through XCUITest does not reach key commands in the simulator; Command-W, the other close key, does.
        XCTContext.runActivity(named: "Arrow keys page and Command-W closes") { _ in
            openPier(in: app)
            app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: [])
            expectPage("Video", "2 of 4", in: app)
            app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: [])
            expectPage("Photo", "1 of 4", in: app)
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(app.buttons["mediaGallery.close"].waitForNonExistence(timeout: 5))
        }
    }

    // Review captures only; routine runs skip the launch.
    @MainActor func testTheGalleryInDarkMode() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HAUS_UI_CAPTURES"] == "1", "Captures only")
        let app = openAlex(appearance: "dark")
        openPier(in: app)
        expectPage("Photo", "1 of 4", in: app)
        capture(app, "gallery-dark", settle: 1)
        shownPage(in: app)?.swipeLeft()
        expectPage("Video", "2 of 4", in: app)
        capture(app, "gallery-dark-video", settle: 1)
        shownPage(in: app)?.tap()
        capture(app, "gallery-dark-bare", settle: 1)
        shownPage(in: app)?.tap()
        tapTile(1, in: app)
        expectPage("Video", "3 of 4", in: app)
        capture(app, "gallery-dark-strip", settle: 1)
    }
}

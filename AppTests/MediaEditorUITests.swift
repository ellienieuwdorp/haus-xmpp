import XCTest

// The photo comes from the attachment panel's recent photos, the simulator's stock ones; the video from
// `-haus-seed-tray`, which seeds the sample chat's tray with the demo photo and clip, as the stock library has no video.
final class MediaEditorUITests: XCTestCase {
    @MainActor private func openAlex(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"] + arguments
        app.isolateMessageStorage()
        app.resetAuthorizationStatus(for: .photos)
        app.launch()
        XCTAssertTrue(app.staticTexts["Alex"].waitForExistence(timeout: 60))
        app.staticTexts["Alex"].tap()
        XCTAssertTrue(app.buttons["attachFile"].waitForExistence(timeout: 60))
        return app
    }

    @MainActor private func tiles(in app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: "attachmentTile")
    }

    @MainActor private func waitFor(_ condition: @escaping () -> Bool, _ message: String, timeout: TimeInterval = 60,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let met = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [met], timeout: timeout), .completed, message, file: file, line: line)
    }

    @MainActor func testCroppingTurningAndDrawingOnAPhotoBeforeSendingIt() {
        continueAfterFailure = false
        let app = openAlex(["-appearanceMode", "light"])
        app.buttons["attachFile"].tap()
        app.allowPhotoAccessIfAsked()
        let photo = app.descendants(matching: .any).matching(identifier: "recentPhoto-0").firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 60))
        photo.tap()
        XCTAssertTrue(app.buttons["editorCropTool"].waitForExistence(timeout: 60), "the photo opens by itself")
        capture(app, "Approval")

        app.buttons["editorCropTool"].tap()
        let done = app.buttons["editorDone"], crop = app.descendants(matching: .any).matching(identifier: "cropArea").firstMatch
        XCTAssertTrue(crop.waitForExistence(timeout: 60))
        XCTAssertGreaterThanOrEqual(done.frame.width, 44)
        XCTAssertEqual(crop.value as? String, "100 percent wide, 100 percent high")
        XCTAssertFalse(app.buttons["cropReset"].exists)
        app.buttons["editorRotate"].tap()
        crop.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.01))
            .press(forDuration: 0.2, thenDragTo: crop.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.25)))
        waitFor({ crop.value as? String != "100 percent wide, 100 percent high" }, "the corner handle cropped the photo")
        XCTAssertTrue(app.buttons["cropReset"].exists)
        capture(app, "Turned and cropped")
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 60))

        app.buttons["editorDrawTool"].tap()
        let canvas = app.descendants(matching: .any).matching(identifier: "drawingCanvas").firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 60))
        XCTAssertFalse(app.buttons["editorUndo"].isEnabled)
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.3))
            .press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.6)))
        waitFor({ app.buttons["editorUndo"].isEnabled }, "the stroke can be undone")
        capture(app, "Draw")
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 60))

        // Sending puts the screen away and leaves nothing behind in the composer.
        app.buttons["approvalSend"].tap()
        XCTAssertTrue(app.buttons["approvalSend"].waitForNonExistence(timeout: 60))
        XCTAssertTrue(tiles(in: app).firstMatch.waitForNonExistence(timeout: 60))
    }

    @MainActor func testTrimmingAVideoFromTheTray() {
        continueAfterFailure = false
        let app = openAlex(["-appearanceMode", "dark", "-haus-seed-tray"])
        let tiles = tiles(in: app)
        waitFor({ tiles.count == 2 }, "the demo photo and video in the tray")

        tiles.element(boundBy: 1).tap()
        let start = app.descendants(matching: .any).matching(identifier: "trimStart").firstMatch
        let summary = app.descendants(matching: .any).matching(identifier: "trimSummary").firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 60))
        XCTAssertGreaterThanOrEqual(start.frame.width, 44)
        let whole = summary.label
        start.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.2, thenDragTo: start.coordinate(withNormalizedOffset: CGVector(dx: 4, dy: 0.5)))
        waitFor({ summary.label != whole }, "the selection got shorter")
        capture(app, "Trimmed")

        app.buttons["approvalCancel"].tap()
        XCTAssertTrue(start.waitForNonExistence(timeout: 60))
        XCTAssertEqual(tiles.element(boundBy: 1).value as? String ?? "", "", "Cancel leaves the tray as it was")
    }
}

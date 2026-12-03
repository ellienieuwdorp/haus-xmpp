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

    @MainActor func testCroppingTurningAndDrawingAPhotoUpdatesItsTile() {
        continueAfterFailure = false
        let app = openAlex(["-appearanceMode", "light"])
        app.buttons["attachFile"].tap()
        app.allowPhotoAccessIfAsked()
        let photo = app.descendants(matching: .any).matching(identifier: "recentPhoto-0").firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 60))
        photo.tap()
        let tile = tiles(in: app).firstMatch
        XCTAssertTrue(tile.waitForExistence(timeout: 60))
        XCTAssertEqual(tile.value as? String ?? "", "")

        tile.tap()
        let done = app.buttons["editorDone"], crop = app.descendants(matching: .any).matching(identifier: "cropArea").firstMatch
        XCTAssertTrue(crop.waitForExistence(timeout: 60), "the editor opens on the crop tool")
        XCTAssertGreaterThanOrEqual(done.frame.width, 44)
        XCTAssertEqual(crop.value as? String, "100 percent wide, 100 percent high")
        capture(app, "Crop, light")

        app.buttons["editorRotate"].tap()
        crop.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.01))
            .press(forDuration: 0.2, thenDragTo: crop.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.25)))
        waitFor({ crop.value as? String != "100 percent wide, 100 percent high" }, "the corner handle cropped the photo")
        capture(app, "Turned and cropped, light")

        app.buttons["editorDrawTool"].tap()
        let canvas = app.descendants(matching: .any).matching(identifier: "drawingCanvas").firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 60))
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.3))
            .press(forDuration: 0.1, thenDragTo: canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.6)))
        capture(app, "Draw, light")

        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 60))
        waitFor({ tile.value as? String == "Edited" }, "the tile shows the edit once it is prepared again")
        XCTAssertTrue(app.buttons["sendMessage"].isEnabled)
        capture(app, "Tray after the edit, light")

        // Revert, inside the editor, gives the photo back as it was picked.
        tile.tap()
        XCTAssertTrue(app.buttons["editorRevert"].waitForExistence(timeout: 60))
        app.buttons["editorRevert"].tap()
        waitFor({ tile.value as? String ?? "" == "" }, "reverted")
    }

    @MainActor func testTrimmingAVideoAndTheEditorInDark() {
        continueAfterFailure = false
        let app = openAlex(["-appearanceMode", "dark", "-haus-seed-tray"])
        let tiles = tiles(in: app)
        waitFor({ tiles.count == 2 }, "the demo photo and video in the tray", timeout: 30)

        tiles.element(boundBy: 0).tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "cropArea").firstMatch.waitForExistence(timeout: 60))
        capture(app, "Crop, dark")
        app.buttons["editorDrawTool"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "drawingCanvas").firstMatch.waitForExistence(timeout: 60))
        capture(app, "Draw, dark")
        app.buttons["editorCancel"].tap()
        XCTAssertTrue(app.buttons["editorCancel"].waitForNonExistence(timeout: 60))
        XCTAssertEqual(tiles.element(boundBy: 0).value as? String ?? "", "", "Cancel leaves the photo as it was")

        let video = tiles.element(boundBy: 1)
        video.tap()
        let start = app.descendants(matching: .any).matching(identifier: "trimStart").firstMatch
        let summary = app.descendants(matching: .any).matching(identifier: "trimSummary").firstMatch
        XCTAssertTrue(start.waitForExistence(timeout: 60))
        XCTAssertGreaterThanOrEqual(start.frame.width, 44)
        let whole = summary.label
        capture(app, "Trim, dark")
        start.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5))
            .press(forDuration: 0.2, thenDragTo: start.coordinate(withNormalizedOffset: CGVector(dx: 4, dy: 0.5)))
        waitFor({ summary.label != whole }, "the selection got shorter")
        capture(app, "Trimmed, dark")
        app.buttons["editorDone"].tap()
        waitFor({ video.value as? String == "Edited" }, "the trimmed video is prepared again", timeout: 30)
    }
}

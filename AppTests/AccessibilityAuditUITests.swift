import XCTest

// Contrast is left out: that audit also judges system controls and text on glass. `AppearanceStoreTests` checks bubbles,
// prominent buttons, initials and sender names.
final class AccessibilityAuditUITests: XCTestCase {
    private static let types: XCUIAccessibilityAuditType = [.hitRegion, .elementDetection, .sufficientElementDescription]

    @MainActor private func audit(_ app: XCUIApplication, _ screen: String, except skipped: XCUIAccessibilityAuditType = []) throws {
        try XCTContext.runActivity(named: "Audit: \(screen)") { _ in
            capture(app, screen)
            try app.performAccessibilityAudit(for: Self.types.subtracting(skipped))
        }
    }

    @MainActor func testSampleScreens() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demo-request", "-demo-unread", "-demo-reactions", "-demo-unreadable", "-demo-failed", "-demo-own-device",
                               "-demo-sign-in-paused"]
        app.isolateMessageStorage()
        app.resetAuthorizationStatus(for: .photos)
        app.launch()
        let request = app.buttons["chat.robin@preview.local"]
        XCTAssertTrue(request.waitForExistence(timeout: 60))
        try audit(app, "Chats")
        let retry = app.buttons["signInPaused.retry"], review = app.buttons["ownDeviceReview.open"]
        XCTAssertGreaterThanOrEqual(retry.frame.height.rounded(), 44)
        XCTAssertLessThan(retry.frame.maxY, review.frame.minY, "the connection comes before the devices")

        request.tap()
        XCTAssertTrue(app.buttons["acceptRequest"].waitForExistence(timeout: 60))
        try audit(app, "Message request")
        app.buttons["BackButton"].tap()

        app.buttons["chat.alex@preview.local"].tap()
        let attach = app.buttons["attachFile"]
        XCTAssertTrue(attach.waitForExistence(timeout: 60))
        // Element detection reads messages blurred under the glass header as text of its own, depending on the colours.
        try audit(app, "Newest messages and the composer", except: .elementDetection)
        // Held at the end, so the timeline stops there instead of coasting.
        let timeline = app.collectionViews["conversation.timeline"]
        let upper = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let lower = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        upper.press(forDuration: 0.05, thenDragTo: lower, withVelocity: .default, thenHoldForDuration: 0.3)
        try audit(app, "Earlier messages", except: .elementDetection)

        attach.tap()
        app.allowPhotoAccessIfAsked()
        let photo = app.descendants(matching: .any).matching(identifier: "recentPhoto-0").firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 60))
        try audit(app, "Attachment panel", except: .elementDetection)
        photo.tap()
        XCTAssertTrue(app.buttons["editorCropTool"].waitForExistence(timeout: 60))
        try audit(app, "Photo to approve", except: .elementDetection)
        app.buttons["editorCropTool"].tap()
        XCTAssertTrue(app.buttons["editorRotate"].waitForExistence(timeout: 60))
        try audit(app, "Crop", except: .elementDetection)
        app.buttons["editorCancel"].tap()
        app.buttons["approvalCancel"].tap()
        XCTAssertTrue(app.buttons["chatDetails"].waitForExistence(timeout: 60))

        app.buttons["chatDetails"].tap()
        XCTAssertTrue(app.buttons["encryptionDetails"].waitForExistence(timeout: 60))
        // The page shows the contact's address, which the audit does not take for words.
        try audit(app, "Chat details", except: .sufficientElementDescription)
        app.buttons["BackButton"].tap()
        XCTAssertTrue(attach.waitForExistence(timeout: 60))
        app.buttons["BackButton"].tap()

        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 60))
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.buttons["appearanceRow"].waitForExistence(timeout: 60))
        try audit(app, "Settings")
    }

    @MainActor func testSignedOutScreens() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.isolateMessageStorage()
        app.launch()
        let signIn = app.buttons["emptySignIn"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 60))
        try audit(app, "No account")
        // The hit area audit passes a 28 pt button.
        for button in [signIn, app.buttons["Explore sample conversations"]] {
            XCTAssertGreaterThanOrEqual(button.frame.height.rounded(), 44, button.label)
        }
        signIn.tap()
        XCTAssertTrue(app.buttons["Connect"].waitForExistence(timeout: 60))
        try audit(app, "Sign in")
    }
}

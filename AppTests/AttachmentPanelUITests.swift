import XCTest

// Sample chats accept files locally (nothing is uploaded), so no lab is needed; photos are the simulator's stock ones.
final class AttachmentPanelUITests: XCTestCase {
    @MainActor private func openAlex(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"] + arguments
        app.isolateMessageStorage()
        // An answer from an earlier run stays with the simulator and its clones.
        app.resetAuthorizationStatus(for: .photos)
        app.launch()
        XCTAssertTrue(app.staticTexts["Alex"].waitForExistence(timeout: 60))
        app.staticTexts["Alex"].tap()
        XCTAssertTrue(app.buttons["attachFile"].waitForExistence(timeout: 60))
        return app
    }

    @MainActor private func composer(in app: XCUIApplication) -> XCUIElement {
        let field = app.textFields["messageComposer"]
        return field.exists ? field : app.textViews["messageComposer"]
    }

    // Matched by identifier: a tile's element type follows its accessibility traits, not its view class.
    @MainActor private func photo(_ index: Int, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "recentPhoto-\(index)").firstMatch
    }

    @MainActor private func openPanel(in app: XCUIApplication) {
        app.buttons["attachFile"].tap()
        app.allowPhotoAccessIfAsked()
        XCTAssertTrue(app.buttons["attachPhotos"].waitForExistence(timeout: 60), "The panel's chips")
        XCTAssertEqual(app.buttons["attachFile"].label, "Close attachments")
    }

    // The letters, rather than the panel, are the keyboard: the panel has no keys.
    @MainActor private func lettersUp(in app: XCUIApplication) -> Bool { app.keyboards.keys.count > 10 }

    @MainActor private func waitForLetters(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let up = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.lettersUp(in: app) }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [up], timeout: 60), .completed, "The letters are back", file: file, line: line)
    }

    // Where the composer comes to rest: the same place in two looks, which the waiter takes a second apart.
    @MainActor private func restingTop(of attach: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        var last = attach.frame.minY
        let rested = NSPredicate { _, _ in
            let top = attach.frame.minY
            defer { last = top }
            return top == last
        }
        let outcome = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: rested, object: nil)], timeout: 60)
        XCTAssertEqual(outcome, .completed, "The composer came to rest", file: file, line: line)
        return last
    }

    private func settle() { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8)) }

    @MainActor func testPanelSwapsWithTheKeyboardAtTheSameHeight() throws {
        continueAfterFailure = false
        let app = openAlex()
        let attach = app.buttons["attachFile"]
        XCTAssertGreaterThanOrEqual(attach.frame.width, 44)
        XCTAssertGreaterThanOrEqual(attach.frame.height, 44)
        XCTAssertEqual(attach.label, "Add attachment")
        app.showKeyboard(tapping: composer(in: app))
        let keyboardTop = restingTop(of: attach)
        capture(app, "Letters")

        openPanel(in: app)
        // Cached from the keyboard just shown, so the composer stays exactly where the keyboard left it.
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        XCTAssertFalse(lettersUp(in: app), "The panel replaced the letters")
        XCTAssertTrue(photo(0, in: app).waitForExistence(timeout: 60))
        let rail = app.descendants(matching: .any).matching(identifier: "recentPhotos").firstMatch
        XCTAssertGreaterThan(rail.frame.minY, attach.frame.maxY, "The panel sits under the composer")
        // UIKit can assert while it sets up scroll edge pockets for a scroll view in the keyboard window.
        let panel = app.otherElements["attachmentPanel"]
        XCTAssertTrue(panel.exists, "The panel is in the accessibility tree")
        for kind in [XCUIElement.ElementType.scrollView, .collectionView, .table, .textView] {
            XCTAssertEqual(panel.descendants(matching: kind).count, 0, "No \(kind.rawValue) in the panel")
        }
        capture(app, "Panel in place of the letters", settle: 0.6)

        // The × brings the letters back in place of the panel; the field keeps its focus, so nothing moves.
        attach.tap()
        XCTAssertTrue(app.buttons["attachPhotos"].waitForNonExistence(timeout: 60))
        waitForLetters(in: app)
        XCTAssertEqual(attach.label, "Add attachment")
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        capture(app, "Letters after the ×")

        // So does tapping the field while the panel is up.
        openPanel(in: app)
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        composer(in: app).tap()
        XCTAssertTrue(app.buttons["attachPhotos"].waitForNonExistence(timeout: 60))
        waitForLetters(in: app)
        XCTAssertEqual(attach.label, "Add attachment")
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)

        // The letters type into the field the panel shared.
        composer(in: app).typeText("Hi")
        XCTAssertEqual(composer(in: app).value as? String, "Hi")
    }

    @MainActor func testPanelFromRestAndDragDismissal() throws {
        continueAfterFailure = false
        let app = openAlex()
        let attach = app.buttons["attachFile"]
        let timeline = app.collectionViews["conversation.timeline"]
        let rest = restingTop(of: attach)
        // The keyboard's height, so the panel opened from rest has one to copy.
        app.showKeyboard(tapping: composer(in: app))
        let keyboardTop = restingTop(of: attach)
        timeline.swipeDown()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 60))
        XCTAssertEqual(restingTop(of: attach), rest, accuracy: 1)

        openPanel(in: app)
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        XCTAssertFalse(lettersUp(in: app), "The panel, not the letters")
        attach.tap()
        XCTAssertTrue(app.buttons["attachPhotos"].waitForNonExistence(timeout: 60))
        waitForLetters(in: app)
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)

        // An interactive drag puts the panel away like a keyboard.
        openPanel(in: app)
        timeline.swipeDown()
        XCTAssertTrue(app.buttons["attachPhotos"].waitForNonExistence(timeout: 60))
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in attach.label == "Add attachment" }, object: nil)], timeout: 60)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Nothing takes the panel's place")
        XCTAssertEqual(restingTop(of: attach), rest, accuracy: 1)

        // The field, focused again, gets the letters rather than the panel.
        app.showKeyboard(tapping: composer(in: app))
        waitForLetters(in: app)
        XCTAssertFalse(app.buttons["attachPhotos"].exists)
    }

    // Closing the menu without an action, or with one that presents nothing (a star), brings the panel back; Reply
    // takes the composer, so the letters come up for it.
    @MainActor func testMessageMenuGivesThePanelBack() throws {
        continueAfterFailure = false
        let app = openAlex()
        let attach = app.buttons["attachFile"]
        let message = app.textViews.containing(NSPredicate(format: "value == %@", "See you there!")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 60))
        app.showKeyboard(tapping: composer(in: app))
        let keyboardTop = restingTop(of: attach)
        openPanel(in: app)
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        func openMenu() {
            message.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
            XCTAssertTrue(app.buttons["Reply"].waitForExistence(timeout: 60))
        }
        func panelCameBack(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(app.buttons["Reply"].waitForNonExistence(timeout: 60), file: file, line: line)
            XCTAssertTrue(app.buttons["attachPhotos"].waitForExistence(timeout: 60), "The panel came back", file: file, line: line)
            XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1, file: file, line: line)
            XCTAssertFalse(lettersUp(in: app), file: file, line: line)
            XCTAssertEqual(attach.label, "Close attachments", file: file, line: line)
        }

        openMenu()
        app.buttons["Dismiss"].firstMatch.tap()
        panelCameBack()

        openMenu()
        app.buttons["Star message"].tap()
        panelCameBack()

        // The field it came back on still swaps to the letters in place.
        attach.tap()
        waitForLetters(in: app)
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)

        openPanel(in: app)
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        openMenu()
        app.buttons["Reply"].tap()
        XCTAssertTrue(app.buttons["cancelReply"].waitForExistence(timeout: 60))
        waitForLetters(in: app)
        XCTAssertFalse(app.buttons["attachPhotos"].exists)
        XCTAssertEqual(attach.label, "Add attachment")
    }

    @MainActor func testAppearanceChangeKeepsThePanelUp() throws {
        continueAfterFailure = false
        XCUIDevice.shared.appearance = .light
        addTeardownBlock { @MainActor in XCUIDevice.shared.appearance = .light }
        let app = openAlex(["-appearanceMode", "automatic"])
        let attach = app.buttons["attachFile"]
        app.showKeyboard(tapping: composer(in: app))
        let keyboardTop = restingTop(of: attach)
        openPanel(in: app)
        XCTAssertTrue(photo(0, in: app).waitForExistence(timeout: 60))
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        capture(app, "Panel, light")

        XCUIDevice.shared.appearance = .dark
        settle()
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        XCTAssertTrue(app.buttons["attachPhotos"].exists, "The panel is still up")
        XCTAssertFalse(lettersUp(in: app))
        XCTAssertEqual(attach.label, "Close attachments")
        capture(app, "Panel after the switch to dark")

        attach.tap()
        XCTAssertTrue(app.buttons["attachPhotos"].waitForNonExistence(timeout: 60))
        waitForLetters(in: app)
        XCTAssertEqual(attach.label, "Add attachment")
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        capture(app, "Letters after the ×, dark")

        // And back, with the letters up this time: they stay up too.
        XCUIDevice.shared.appearance = .light
        settle()
        waitForLetters(in: app)
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        capture(app, "Letters after the switch back to light")
        openPanel(in: app)
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)

        // The app switcher's snapshots render the chat in both appearances, so leaving the app rebuilds the composer
        // twice; "+" still finds the field afterwards.
        attach.tap()
        waitForLetters(in: app)
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 60))
        _ = restingTop(of: attach)
        openPanel(in: app)

        // A panel that was up comes back with the app, as the keyboard it stands in for does.
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.activate()
        XCTAssertTrue(settings.navigationBars.firstMatch.waitForExistence(timeout: 60))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 60))
        XCTAssertTrue(app.buttons["attachPhotos"].waitForExistence(timeout: 60), "The panel came back")
        XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1)
        XCTAssertEqual(attach.label, "Close attachments")
        XCTAssertFalse(lettersUp(in: app))
    }

    // Sending the tray is covered by AttachmentDispatchTests.
    @MainActor func testRailPickerAndPanelLifecycle() throws {
        continueAfterFailure = false
        let app = openAlex()
        let attach = app.buttons["attachFile"]
        let timeline = app.collectionViews["conversation.timeline"]
        let reset = NSPredicate { _, _ in attach.label == "Add attachment" }
        let send = app.buttons["approvalSend"], cancel = app.buttons["approvalCancel"]

        XCTContext.runActivity(named: "A recent photo opens by itself and closing it gives the panel back") { _ in
            openPanel(in: app)
            XCTAssertTrue(photo(0, in: app).waitForExistence(timeout: 60))
            photo(0, in: app).tap()
            XCTAssertTrue(send.waitForExistence(timeout: 60))
            XCTAssertFalse(app.buttons["approvalRemove"].exists, "One photo alone has nothing to switch to or take out")
            cancel.tap()
            XCTAssertTrue(send.waitForNonExistence(timeout: 60))
            XCTAssertTrue(app.buttons["attachPhotos"].waitForExistence(timeout: 60))
            XCTAssertFalse(app.buttons["removeAttachment"].exists, "Nothing stays in the composer")
            _ = restingTop(of: attach)
        }

        XCTContext.runActivity(named: "An interactive drag puts the panel away like a keyboard") { _ in
            timeline.swipeDown()
            XCTAssertTrue(app.buttons["attachPhotos"].waitForNonExistence(timeout: 60))
            // The × turns back into a +.
            wait(for: [XCTNSPredicateExpectation(predicate: reset, object: nil)], timeout: 60)
        }

        XCTContext.runActivity(named: "Turning the phone closes the panel and the composer returns down") { _ in
            // Closed, because the keyboard guide would keep the old size.
            openPanel(in: app)
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(app.buttons["attachPhotos"].waitForNonExistence(timeout: 60))
            XCUIDevice.shared.orientation = .portrait
            let window = app.windows.firstMatch
            let upright = NSPredicate { _, _ in window.frame.height > window.frame.width }
            wait(for: [XCTNSPredicateExpectation(predicate: upright, object: nil)], timeout: 60)
            wait(for: [XCTNSPredicateExpectation(predicate: reset, object: nil)], timeout: 60)
        }

        XCTContext.runActivity(named: "Leaving takes the panel; a second chat's panel still shows the photos") { _ in
            openPanel(in: app)
            app.buttons["BackButton"].tap()
            XCTAssertTrue(app.staticTexts["Maya"].waitForExistence(timeout: 60))
            XCTAssertFalse(app.buttons["attachPhotos"].exists)
            // The recent photos are one library for the whole app, so a second chat's panel must get the tiles even
            // though the library already counts as read.
            app.staticTexts["Maya"].tap()
            XCTAssertTrue(attach.waitForExistence(timeout: 60))
            _ = restingTop(of: attach)
            attach.tap()
            XCTAssertTrue(app.buttons["attachPhotos"].waitForExistence(timeout: 60), "The panel's chips")
            XCTAssertTrue(photo(0, in: app).waitForExistence(timeout: 60), "Maya's panel shows the recent photos")
            app.buttons["BackButton"].tap()
            XCTAssertTrue(app.staticTexts["Alex"].waitForExistence(timeout: 60))
            app.staticTexts["Alex"].tap()
            XCTAssertTrue(attach.waitForExistence(timeout: 60))
            XCTAssertEqual(attach.label, "Add attachment")
            XCTAssertFalse(app.buttons["attachPhotos"].exists)
        }

        XCTContext.runActivity(named: "Several picked photos open together, to look through and take out") { _ in
            app.pickPhotos(2)
            app.buttons["approvalRemove"].tap()
            XCTAssertTrue(app.buttons["approvalRemove"].waitForNonExistence(timeout: 60))
            XCTAssertTrue(send.exists)
            cancel.tap()
            XCTAssertTrue(send.waitForNonExistence(timeout: 60))
        }
    }

    // Grants limited access through the system prompt and resets it afterwards; the next panel asks again (see
    // `allowPhotoAccessIfAsked`). Turning the phone under the picker closes the panel for good.
    @MainActor func testSelectMoreGivesThePanelBackUnlessItWasClosed() throws {
        continueAfterFailure = false
        addTeardownBlock { @MainActor in
            XCUIDevice.shared.orientation = .portrait
            XCUIApplication().resetAuthorizationStatus(for: .photos)
        }
        let app = openAlex()
        let attach = app.buttons["attachFile"]
        let selectMore = app.buttons["selectMorePhotos"]
        // The limited-library picker runs out of process: tap the centres of its elements.
        let centre = CGVector(dx: 0.5, dy: 0.5)
        let pickerCancel = app.buttons["Cancel"]
        app.showKeyboard(tapping: composer(in: app))
        let keyboardTop = restingTop(of: attach)

        attach.tap()
        let limit = XCUIApplication.photoPromptButton("Limit Access…", "Select Photos")
        guard limit.waitForExistence(timeout: 60) else {
            XCTFail("The photo access prompt offers to limit access")
            throw XCTestError(.timeoutWhileWaiting)
        }
        limit.tap()
        let grid = app.images.matching(identifier: "PXGGridLayout-Info")
        XCTAssertTrue(grid.firstMatch.waitForExistence(timeout: 60))
        grid.firstMatch.coordinate(withNormalizedOffset: centre).tap()
        app.buttons["Update"].coordinate(withNormalizedOffset: centre).tap()
        XCTAssertTrue(pickerCancel.waitForNonExistence(timeout: 60))
        // The prompt's own picker took the field's focus, and the panel with it.
        _ = restingTop(of: attach)
        if attach.label == "Add attachment" { openPanel(in: app) }
        XCTAssertTrue(selectMore.waitForExistence(timeout: 60), "The panel offers Select More")
        settle()
        XCTAssertEqual(attach.label, "Close attachments")
        capture(app, "Panel with limited access")

        func openPicker(file: StaticString = #filePath, line: UInt = #line) {
            selectMore.tap()
            XCTAssertTrue(pickerCancel.waitForExistence(timeout: 60), "The limited-library picker", file: file, line: line)
            settle()
        }
        func panelIsBack(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(pickerCancel.waitForNonExistence(timeout: 60), file: file, line: line)
            XCTAssertTrue(selectMore.waitForExistence(timeout: 60), "The panel came back", file: file, line: line)
            settle()
            XCTAssertFalse(lettersUp(in: app), file: file, line: line)
            XCTAssertEqual(attach.label, "Close attachments", file: file, line: line)
            XCTAssertEqual(restingTop(of: attach), keyboardTop, accuracy: 1, file: file, line: line)
        }

        XCTContext.runActivity(named: "The panel comes back when the picker closes") { _ in
            openPicker()
            pickerCancel.coordinate(withNormalizedOffset: centre).tap()
            panelIsBack()
        }

        XCTContext.runActivity(named: "Turning the phone under the picker closes the panel for good") { _ in
            openPicker()
            XCUIDevice.shared.orientation = .landscapeLeft
            settle()
            XCUIDevice.shared.orientation = .portrait
            let window = app.windows.firstMatch
            let upright = NSPredicate { _, _ in window.frame.height > window.frame.width }
            wait(for: [XCTNSPredicateExpectation(predicate: upright, object: nil)], timeout: 60)
            settle()
            pickerCancel.coordinate(withNormalizedOffset: centre).tap()
            XCTAssertTrue(pickerCancel.waitForNonExistence(timeout: 60))
            settle()
            XCTAssertFalse(selectMore.exists, "The panel stays away")
            XCTAssertFalse(app.buttons["attachPhotos"].exists)
            XCTAssertEqual(attach.label, "Add attachment")
            capture(app, "After the picker closed over a rotation")
        }
    }
}

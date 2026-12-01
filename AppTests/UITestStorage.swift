import XCTest

extension XCUIApplication {
    // Reuse this namespace across launches in one test; never share fixtures with the preview.
    func isolateMessageStorage() {
        for key in ["HAUS_LAB_HOST", "HAUS_LAB_CA_DER"] {
            if let value = ProcessInfo.processInfo.environment[key] { launchEnvironment[key] = value }
        }
        launchEnvironment["XMPP_UI_TEST_STORE"] = UUID().uuidString
    }

    func openEncryptionDetails() {
        buttons["chatDetails"].tap()
        let row = buttons["encryptionDetails"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        // The row pushes inside the details sheet; a device row tapped mid-transition is swallowed: wait for the push.
        let page = navigationBars.matching(NSPredicate(format: "identifier IN %@", ["Devices & Encryption", "Group details"])).firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.8))
    }

    // Back to the chat's details inside their sheet, then the sheet's close button back to the chat.
    func closeEncryptionDetails() {
        let back = navigationBars.buttons["BackButton"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        let close = buttons["closeChatDetails"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
    }
}

nonisolated(unsafe) let serverHeldLabel = NSPredicate(format: "label CONTAINS 'Sent' OR label CONTAINS 'Delivered' OR label CONTAINS 'Read'")

extension XCUIApplication {
    // Waiting for one exact state (running or suspended) runs out its whole timeout whenever the app lands in the other.
    func waitForBackground(timeout: TimeInterval = 10) -> Bool {
        let background = NSPredicate { object, _ in
            [.runningBackground, .runningBackgroundSuspended].contains((object as? XCUIApplication)?.state)
        }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: background, object: self)], timeout: timeout) == .completed
    }

    // Settings is a sheet whose pages push inside it; only its root has Done.
    static let settingsPages = ["Account", "Your Devices", "Notifications", "Privacy", "Blocked", "Appearance", "About"]

    private var showsSettingsPage: Bool { Self.settingsPages.contains { navigationBars[$0].exists } }

    // The page's own bar: a chat pushed under the sheet has a Back button too.
    func popToSettings() {
        for _ in 0..<3 {
            guard let page = Self.settingsPages.first(where: { navigationBars[$0].exists }) else { return }
            navigationBars[page].buttons["BackButton"].tap()
        }
    }

    // From the chats or from any page of the sheet.
    func openSettings() {
        if !navigationBars["Settings"].exists, !showsSettingsPage { buttons["Settings"].tap() }
        popToSettings()
        XCTAssertTrue(navigationBars["Settings"].waitForExistence(timeout: 5), "the Settings sheet's root")
    }

    func openSettingsPage(_ row: String) {
        openSettings()
        let link = buttons[row]
        for _ in 0..<4 where !link.isHittable { swipeUp() }
        link.tap()
    }

    func returnToChats() {
        popToSettings()
        if navigationBars["Settings"].exists, buttons["Done"].exists { buttons["Done"].tap(); return }
        if buttons["Chats"].exists { buttons["Chats"].tap(); return }
        if buttons["BackButton"].exists { buttons["BackButton"].tap() }
    }
}

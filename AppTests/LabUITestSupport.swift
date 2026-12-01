import XCTest

// Exported as `HAUS_LAB_*` and `XMPP_*`; see AppTests/README.md.
struct LabFixture {
    let username: String
    let password: String
    private let environment: [String: String]

    init(requiring required: [String] = ["XMPP_OMEMO_PEER"], orSkip reason: String) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let username = environment["HAUS_LAB_USERNAME"], let password = environment["HAUS_LAB_PASSWORD"],
              required.allSatisfy({ environment[$0] != nil }) else { throw XCTSkip(reason) }
        self.username = username
        self.password = password
        self.environment = environment
    }

    subscript(key: String) -> String? { environment[key] }
    var peer: String { environment["XMPP_OMEMO_PEER"] ?? "" }

    @MainActor func launch(arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-lab-ui-test"] + arguments
        app.launchEnvironment = ["HAUS_LAB_USERNAME": username, "HAUS_LAB_PASSWORD": password]
        app.isolateMessageStorage()
        app.launch()
        return app
    }
}

extension XCUIApplication {
    func connectToLab(timeout: TimeInterval = 30) {
        openSettings()
        let connected = staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Connected")).firstMatch
        if buttons["accountSignIn"].exists {
            buttons["accountSignIn"].tap()
        } else {
            // An account is set. A Disconnect needs Connect; a relaunch on isolated storage keeps the account but not its
            // password, which needs Sign in again; otherwise it reconnects by itself.
            buttons["accountRow"].tap()
            let reconnect = buttons["reconnect"], signInAgain = buttons["signInAgain"]
            _ = reconnect.waitForExistence(timeout: 2) || signInAgain.exists
            if reconnect.exists { reconnect.tap() }
            guard signInAgain.exists else {
                XCTAssertTrue(connected.waitForExistence(timeout: timeout), "the lab account connects")
                return
            }
            signInAgain.tap()
        }
        let consent = switches["labConsent"]
        XCTAssertTrue(consent.waitForExistence(timeout: 5))
        consent.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        // A local proxy on another port, for example one that adds latency.
        if let port = ProcessInfo.processInfo.environment["HAUS_LAB_PORT"] {
            buttons["Advanced"].tap()
            let host = textFields["serverHost"]
            XCTAssertTrue(host.waitForExistence(timeout: 5))
            host.tap()
            host.typeText("localhost")
            buttons["Direct TLS"].tap()
            textFields["serverPort"].tap()
            textFields["serverPort"].typeText(port)
        }
        buttons["Connect"].tap()
        // The system asks once per install: stop at whichever comes first. A sign-in that succeeds closes Settings.
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in allow.exists || !consent.exists }, object: nil)
        _ = XCTWaiter().wait(for: [settled], timeout: timeout)
        if allow.exists { allow.tap() }
        XCTAssertTrue(consent.waitForNonExistence(timeout: timeout), "the sign-in form closes")
        openSettings()
        XCTAssertTrue(connected.waitForExistence(timeout: timeout), "the lab account connects")
    }

    func disconnectFromLab() {
        openSettingsPage("accountRow")
        let disconnect = buttons["Disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5))
        disconnect.tap()
    }

    // A multiline SwiftUI text field is exposed as a text view on some runtimes.
    var messageComposer: XCUIElement {
        let field = textFields["messageComposer"]
        return field.exists ? field : textViews["messageComposer"]
    }

    @discardableResult func startChat(with address: String) -> XCUIElement {
        returnToChats()
        buttons["newConversation"].tap()
        textFields["newChatAddress"].tap()
        textFields["newChatAddress"].typeText(address)
        buttons["startChat"].tap()
        // With the address field focused, the first tap on iOS 27 can only end editing.
        if !buttons["chatDetails"].waitForExistence(timeout: 4), buttons["startChat"].exists { buttons["startChat"].tap() }
        let composer = messageComposer
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        return composer
    }

    func selectModernOMEMO() {
        let version = buttons.matching(NSPredicate(format: "label CONTAINS %@", "OMEMO · compatible")).firstMatch
        for _ in 0..<5 { if version.isHittable { break }; swipeUp() }
        XCTAssertTrue(version.isHittable)
        version.tap()
        XCTAssertTrue(buttons["OMEMO 2"].waitForExistence(timeout: 5))
        buttons["OMEMO 2"].tap()
        let rows = encryptionDeviceRows(group: false)
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 15))
        for _ in 0..<5 { if rows.firstMatch.isHittable { break }; swipeDown() }
    }

    // One fingerprint at a time through the same review a person uses. Accepted is not verified.
    func acceptPendingDevices(group: Bool = false, onReview: () -> Void = {}) {
        let page = navigationBars[group ? "Group details" : "Devices & Encryption"]
        let rows = encryptionDeviceRows(group: group)
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 20))
        let pending = rows.matching(NSPredicate(format: "label CONTAINS %@", "Review required")).firstMatch
        let accept = buttons["Accept without verifying"]
        var quietScreens = 0
        for _ in 0..<40 {
            guard pending.exists else {
                // A group's member list can run past the screen: look further down twice before calling it done.
                guard group, quietScreens < 2 else { break }
                quietScreens += 1
                swipeUp()
                continue
            }
            quietScreens = 0
            for _ in 0..<5 { if pending.isHittable { break }; swipeUp() }
            // A row sliding under the navigation bar still reports hittable, but the bar takes the tap.
            if pending.frame.midY < page.frame.maxY + 8 { swipeDown() }
            pending.tap()
            // The list reloads after a version change or an acceptance; a tap that lands mid-reload is retried once.
            if !accept.waitForExistence(timeout: 5) { pending.tap() }
            XCTAssertTrue(accept.waitForExistence(timeout: 10))
            onReview()
            accept.tap()
            XCTAssertTrue(page.waitForExistence(timeout: 15))
        }
        XCTAssertFalse(pending.exists, "every device was reviewed")
    }

    private func encryptionDeviceRows(group: Bool) -> XCUIElementQuery {
        buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", group ? "groupDevice." : "encryptionDevice."))
    }
}

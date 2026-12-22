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

    // Both sides read OMEMO 2, so their chat uses it.
    func waitForModernOMEMO() {
        let rows = encryptionDeviceRows(group: false)
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 15))
        // The row reads as one element, its value beside or inside the label.
        let row = NSPredicate(format: "label BEGINSWITH 'Encryption version' AND (label CONTAINS 'OMEMO 2' OR value CONTAINS 'OMEMO 2')")
        let version = descendants(matching: .any).matching(row).firstMatch
        for _ in 0..<5 { if version.isHittable { break }; swipeUp() }
        XCTAssertTrue(version.waitForExistence(timeout: 15))
        for _ in 0..<5 { if rows.firstMatch.isHittable { break }; swipeDown() }
    }

    // Nothing asks for approval: every device of the lab's accounts is new, and none is verified.
    func waitForTrustedDevices(group: Bool = false) {
        let rows = encryptionDeviceRows(group: group)
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 20))
        XCTAssertFalse(rows.matching(NSPredicate(format: "label CONTAINS %@", "Review required")).firstMatch.exists)
    }

    private func encryptionDeviceRows(group: Bool) -> XCUIElementQuery {
        buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", group ? "groupDevice." : "encryptionDevice."))
    }
}

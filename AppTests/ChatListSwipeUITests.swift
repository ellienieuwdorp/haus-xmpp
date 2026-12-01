import XCTest

// Mute is local. The demo seeds Maya as muted always; `-demo-typing` leaves Alex typing.
final class ChatListSwipeUITests: XCTestCase {
    @MainActor func testSwipePinAndMuteThenUnmuteFromDetails() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demo-typing"]
        app.isolateMessageStorage()
        app.launch()

        let alex = app.buttons["chat.alex@preview.local"], maya = app.buttons["chat.maya@preview.local"]
        XCTAssertTrue(alex.waitForExistence(timeout: 15))
        XCTAssertEqual(maya.value as? String, "Muted", "The demo's muted sample")
        let mute = app.buttons["Mute"]

        XCTContext.runActivity(named: "A typing peer's row says so in place of the preview") { _ in
            XCTAssertTrue(alex.staticTexts["typing…"].exists)
            // The hidden preview keeps the row's height: Alex's row matches Maya's.
            XCTAssertEqual(alex.frame.height, maya.frame.height, accuracy: 1)
            capture(app, "Typing row")
        }

        pinToTheDockThenSearch(alex, mute: mute, in: app)

        XCTContext.runActivity(named: "Mute for 8 hours from the same swipe") { _ in
            let heightBefore = alex.frame.height
            alex.swipeLeft()
            XCTAssertTrue(app.buttons["Unpin"].waitForExistence(timeout: 3), "A pinned row offers Unpin")
            capture(app, "Trailing pin action")
            mute.tap()
            let eightHours = app.buttons["For 8 hours"]
            XCTAssertTrue(eightHours.waitForExistence(timeout: 3))
            XCTAssertTrue(app.buttons["For 1 hour"].exists && app.buttons["For 1 day"].exists && app.buttons["For 1 week"].exists
                          && app.buttons["Always"].exists && app.buttons["Until…"].exists)
            capture(app, "Mute duration dialog")
            XCTAssertFalse((alex.value as? String ?? "").contains("Muted"), "No change before a duration is picked")
            eightHours.tap()
            XCTAssertTrue(wait(alex, value: "Pinned, Muted"), "8 hours must mute the row")
            XCTAssertEqual(alex.frame.height, heightBefore, accuracy: 0.5, "The glyph must not change the row")
            capture(app, "Muted row glyph")
        }

        XCTContext.runActivity(named: "The details row names the mute and ends it") { _ in
            alex.tap()
            let header = app.buttons["chatDetails"]
            XCTAssertTrue(header.waitForExistence(timeout: 10))
            header.tap()
            let row = app.buttons["chatNotifications"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertTrue((row.value as? String ?? "").hasPrefix("Muted until"), String(describing: row.value))
            capture(app, "Details notifications row")
            row.tap()
            let unmute = app.buttons["Unmute"]
            XCTAssertTrue(unmute.waitForExistence(timeout: 3))
            XCTAssertFalse(app.buttons["Mentions only"].exists, "Mentions only is for groups")
            capture(app, "Details notifications menu")
            unmute.tap()
            XCTAssertTrue(wait(row, value: "All messages"))
        }
    }

    @MainActor func testUntilMutesToAChosenTimeEightTomorrowByDefault() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.isolateMessageStorage()
        app.launch()

        let alex = app.buttons["chat.alex@preview.local"]
        XCTAssertTrue(alex.waitForExistence(timeout: 15))
        alex.tap()
        let header = app.buttons["chatDetails"]
        XCTAssertTrue(header.waitForExistence(timeout: 10))
        header.tap()
        let row = app.buttons["chatNotifications"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let until = app.buttons["Until…"]
        XCTAssertTrue(until.waitForExistence(timeout: 3))
        until.tap()
        let confirm = app.buttons["muteUntilConfirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(confirm.isEnabled, "The suggested end lies ahead")
        capture(app, "Mute until sheet")
        confirm.tap()
        XCTAssertTrue(wait(row, prefix: "Muted until tomorrow"), String(describing: row.value))
    }

    // A pinned chat leaves the rows for the dock; search hides the dock and lists the chat as a row again.
    @MainActor private func pinToTheDockThenSearch(_ alex: XCUIElement, mute: XCUIElement, in app: XCUIApplication) {
        XCTContext.runActivity(named: "Pin from the trailing swipe: the chat leaves the rows for the dock") { _ in
            // Every test starts from its own store, where no sample chat is pinned or muted.
            XCTAssertEqual(alex.value as? String ?? "", "")
            alex.swipeLeft()
            let pin = app.buttons["Pin"]
            XCTAssertTrue(pin.waitForExistence(timeout: 3))
            XCTAssertTrue(mute.exists, "Mute sits beside Pin")
            capture(app, "Mute swipe action")
            pin.tap()
            // The pin change lands after the swipe action has closed, so wait for it rather than asserting at once.
            XCTAssertTrue(app.descendants(matching: .any)["pin.alex@preview.local"].waitForExistence(timeout: 5), "Pin must put the chat in the dock")
            XCTAssertTrue(wait(alex, exists: false), "A docked chat is not also a row")
            capture(app, "Dock with one pin")
        }

        XCTContext.runActivity(named: "A tap on a pin opens its chat") { _ in
            app.descendants(matching: .any)["pin.alex@preview.local"].tap()
            XCTAssertTrue(app.descendants(matching: .any)["conversation.timeline"].waitForExistence(timeout: 5), "A tap on a pin must open the chat")
            app.navigationBars.buttons["Chats"].tap()
            XCTAssertTrue(app.descendants(matching: .any)["pinnedDock"].waitForExistence(timeout: 5))
        }

        XCTContext.runActivity(named: "Search hides the dock and lists the pinned chat as a row") { _ in
            app.searchFields.firstMatch.tap()
            XCTAssertTrue(wait(alex, value: "Pinned"), "The pinned chat is a search result")
            XCTAssertFalse(app.descendants(matching: .any)["pinnedDock"].exists, "The dock steps aside while searching")
            capture(app, "Search without the dock")
        }
    }

    // The list applies a pin or mute change a moment after the swipe action or dialog closes.
    @MainActor private func wait(_ element: XCUIElement, value: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", value)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    @MainActor private func wait(_ element: XCUIElement, exists: Bool, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "exists == %@", NSNumber(value: exists))
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    @MainActor private func wait(_ element: XCUIElement, prefix: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value BEGINSWITH %@", prefix)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }
}

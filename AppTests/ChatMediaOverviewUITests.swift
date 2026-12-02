import XCTest

final class ChatMediaOverviewUITests: XCTestCase {
    @MainActor private func openOverview(of chatID: String, in app: XCUIApplication) {
        let chat = app.buttons["chat.\(chatID)"]
        XCTAssertTrue(chat.waitForExistence(timeout: 15))
        chat.tap()
        let details = app.buttons["chatDetails"]
        XCTAssertTrue(details.waitForExistence(timeout: 10))
        details.tap()
        let row = app.buttons["chatMedia"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(row.frame.height, 44)
        row.tap()
        XCTAssertTrue(tab("Media", in: app).waitForExistence(timeout: 5))
    }

    @MainActor private func tab(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.segmentedControls.buttons[title]
    }

    @MainActor private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor private func captureEachTab(_ app: XCUIApplication, _ appearance: String) {
        for title in ["Media", "Links", "Docs"] {
            tab(title, in: app).tap()
            capture(app, "\(title), \(appearance)", settle: 0.5)
        }
    }

    @MainActor func testADirectChatListsItsMediaLinksAndDocuments() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.isolateMessageStorage()
        app.launch()
        openOverview(of: "alex@preview.local", in: app)

        XCTContext.runActivity(named: "Media holds the chat's photos and videos, a video with its length") { _ in
            for id in ["sample-alex-photo", "sample-alex-pier", "sample-alex-sunset", "sample-alex-ferry"] {
                XCTAssertTrue(element("chatMedia.item.\(id)", in: app).waitForExistence(timeout: 10), id)
            }
            let sunset = element("chatMedia.item.sample-alex-sunset", in: app)
            let spoken = NSPredicate(format: "label BEGINSWITH %@", "Video, 6 seconds, from Alex")
            expectation(for: spoken, evaluatedWith: sunset)
            waitForExpectations(timeout: 10)
            XCTAssertTrue(element("chatMedia.item.sample-alex-ferry", in: app).label.contains("from You"))
            XCTAssertEqual(sunset.frame.width, sunset.frame.height, accuracy: 1, "cells are square")
        }

        XCTContext.runActivity(named: "Links lists both links, the café by its preview's title") { _ in
            tab("Links", in: app).tap()
            XCTAssertTrue(element("chatMedia.link.https://example.org/ferry/timetable", in: app).waitForExistence(timeout: 10))
            let cafe = element("chatMedia.link.https://example.org/cafe", in: app)
            XCTAssertTrue(cafe.exists)
            XCTAssertTrue(cafe.label.contains("The Boathouse Café"), cafe.label)
        }

        XCTContext.runActivity(named: "Docs lists the timetable") { _ in
            tab("Docs", in: app).tap()
            let timetable = element("chatMedia.doc.sample-alex-timetable", in: app)
            XCTAssertTrue(timetable.waitForExistence(timeout: 10))
            XCTAssertTrue(timetable.label.contains("ferry-timetable.pdf"), timetable.label)
            timetable.tap()
            let preview = app.navigationBars["ferry-timetable.pdf"]
            XCTAssertTrue(preview.waitForExistence(timeout: 10), "a downloaded document opens in Quick Look")
            capture(app, "Docs, Quick Look", settle: 0.5)
            let close = app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"]
            XCTAssertTrue(close.isHittable)
            close.tap()
            XCTAssertTrue(preview.waitForNonExistence(timeout: 5))
            XCTAssertTrue(timetable.waitForExistence(timeout: 5))
        }

        XCTContext.runActivity(named: "The last tab comes back when the overview opens again") { _ in
            app.navigationBars.buttons["BackButton"].firstMatch.tap()
            app.buttons["chatMedia"].tap()
            XCTAssertTrue(tab("Docs", in: app).waitForExistence(timeout: 5))
            XCTAssertTrue(tab("Docs", in: app).isSelected)
        }

        captureEachTab(app, "light")
        guard ProcessInfo.processInfo.environment["HAUS_UI_CAPTURES"] == "1" else { return }
        app.terminate()
        app.launchArguments = ["-demo", "-appearanceMode", "dark"]
        app.launch()
        openOverview(of: "alex@preview.local", in: app)
        XCTAssertTrue(element("chatMedia.item.sample-alex-sunset", in: app).waitForExistence(timeout: 10))
        captureEachTab(app, "dark")
    }

    @MainActor func testAGroupsOverviewOpensWithEmptyTabs() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demo-group"]
        app.isolateMessageStorage()
        app.launch()
        openOverview(of: "trail@rooms.preview.local", in: app)
        for (title, line) in [("Media", "No media"), ("Links", "No links"), ("Docs", "No documents")] {
            tab(title, in: app).tap()
            XCTAssertTrue(app.staticTexts[line].waitForExistence(timeout: 10), title)
        }
        capture(app, "Group, empty")
    }
}

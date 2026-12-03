import XCTest

final class ChatMediaOverviewUITests: XCTestCase {
    @MainActor private func openChat(_ chatID: String, in app: XCUIApplication) {
        let chat = app.buttons["chat.\(chatID)"]
        XCTAssertTrue(chat.waitForExistence(timeout: 15))
        chat.tap()
    }

    // From the chat: its details page, then the row, which pushes the page over the details.
    @MainActor private func openOverview(in app: XCUIApplication) {
        let details = app.buttons["chatDetails"]
        XCTAssertTrue(details.waitForExistence(timeout: 10))
        details.tap()
        let row = app.buttons["chatMedia"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(row.frame.height, 44)
        row.tap()
        XCTAssertTrue(tab("Media", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(row.waitForNonExistence(timeout: 5), "the page covers the details")
        XCTAssertTrue(app.navigationBars.buttons["BackButton"].firstMatch.isHittable, "the page is pushed, with Back")
        XCTAssertFalse(details.isHittable, "the page covers the chat")
    }

    // Back from the page to the details, then to the chat.
    @MainActor private func backToTheChat(in app: XCUIApplication) {
        let back = app.navigationBars.buttons["BackButton"].firstMatch
        back.tap()
        XCTAssertTrue(tab("Media", in: app).waitForNonExistence(timeout: 5))
        let row = app.buttons["chatMedia"]
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Back leads to the details")
        back.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["chatDetails"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["chatDetails"].isHittable, "then to the chat")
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
        openChat("alex@preview.local", in: app)
        openOverview(in: app)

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

        XCTContext.runActivity(named: "A photo opens in the gallery over the page, which is there again once it closes") { _ in
            element("chatMedia.item.sample-alex-photo", in: app).tap()
            let close = app.buttons["mediaGallery.close"]
            XCTAssertTrue(close.waitForExistence(timeout: 5), "the gallery opened")
            close.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 5))
            XCTAssertTrue(tab("Media", in: app).isHittable)
        }

        XCTContext.runActivity(named: "Links lists both links, the café with its preview") { _ in
            tab("Links", in: app).tap()
            XCTAssertTrue(element("chatMedia.link.https://example.org/ferry/timetable", in: app).waitForExistence(timeout: 10))
            let cafe = element("chatMedia.link.https://example.org/cafe", in: app)
            XCTAssertTrue(cafe.exists)
            for line in ["The Boathouse Café", "Coffee and cardamom buns.", "example.org"] {
                XCTAssertTrue(cafe.label.contains(line), cafe.label)
            }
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

        XCTContext.runActivity(named: "Back leads to the details, then the chat, and the last tab comes back when the overview opens again") { _ in
            backToTheChat(in: app)
            openOverview(in: app)
            XCTAssertTrue(tab("Docs", in: app).isSelected)
            XCTAssertTrue(element("chatMedia.doc.sample-alex-timetable", in: app).waitForExistence(timeout: 10))
        }

        captureEachTab(app, "light")
        captureEachTabInDark(app)
        captureLinkPreviews()
    }

    @MainActor private func captureEachTabInDark(_ app: XCUIApplication) {
        guard ProcessInfo.processInfo.environment["HAUS_UI_CAPTURES"] == "1" else { return }
        app.terminate()
        app.launchArguments = ["-demo", "-appearanceMode", "dark"]
        app.launch()
        openChat("alex@preview.local", in: app)
        openOverview(in: app)
        XCTAssertTrue(element("chatMedia.item.sample-alex-sunset", in: app).waitForExistence(timeout: 10))
        captureEachTab(app, "dark")
    }

    @MainActor private func captureLinkPreviews() {
        guard ProcessInfo.processInfo.environment["HAUS_UI_CAPTURES"] == "1" else { return }
        for (name, arguments) in [("light", []), ("dark", ["-appearanceMode", "dark"]),
                                  ("large text", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])] {
            let app = XCUIApplication()
            app.launchArguments = ["-demo"] + arguments
            app.isolateMessageStorage()
            app.launch()
            openChat("sam@preview.local", in: app)
            openOverview(in: app)
            tab("Links", in: app).tap()
            XCTAssertTrue(element("chatMedia.link.https://example.net/recipes/plum-cake", in: app).waitForExistence(timeout: 10))
            capture(app, "Link previews, \(name)", settle: 0.5)
        }
    }

    @MainActor func testAGroupsOverviewOpensWithEmptyTabs() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demo-group"]
        app.isolateMessageStorage()
        app.launch()
        openChat("trail@rooms.preview.local", in: app)
        openOverview(in: app)
        for (title, line) in [("Media", "No media"), ("Links", "No links"), ("Docs", "No documents")] {
            tab(title, in: app).tap()
            XCTAssertTrue(app.staticTexts[line].waitForExistence(timeout: 10), title)
        }
        capture(app, "Group, empty")

        XCTContext.runActivity(named: "Swipes from the leading edge go back to the details, then the chat") { _ in
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
            XCTAssertTrue(tab("Media", in: app).waitForNonExistence(timeout: 5))
            let row = app.buttons["chatMedia"]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
            XCTAssertTrue(row.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.buttons["chatDetails"].isHittable)
        }
    }
}

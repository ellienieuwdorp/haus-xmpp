import XCTest

// The status mark is an image inside the preview's text, so only its label tells VoiceOver whether the last sent
// message was read. The demo's last messages are read (Alex), delivered (Maya) and held by the server (notes).
final class ChatRowUITests: XCTestCase {
    @MainActor func testPreviewSaysTheLastSentMessageStatus() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.isolateMessageStorage()
        app.launch()

        let alex = app.buttons["chat.alex@preview.local"]
        XCTAssertTrue(alex.waitForExistence(timeout: 15))
        XCTAssertTrue(alex.label.contains("Read See you there!"), alex.label)
        XCTAssertTrue(app.buttons["chat.maya@preview.local"].label.contains("Delivered Always. See you this weekend!"))
        XCTAssertTrue(app.buttons["chat.notes@preview.local"].label.contains("Sent Starred things stay at the top of the list."))
    }

    @MainActor func testStartAChatByContactNameWithoutPreviousMessages() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demo-roster"]
        app.isolateMessageStorage()
        app.launch()

        XCTAssertTrue(app.buttons["chat.alex@preview.local"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["chat.river@preview.local"].exists)
        app.buttons["newConversation"].tap()
        let field = app.textFields["newChatAddress"]
        field.tap()
        field.typeText("zoe gar")
        let person = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Zoë García", "river@preview.local"))
        XCTAssertTrue(person.firstMatch.waitForExistence(timeout: 4))
        XCTAssertEqual(person.count, 1)
        person.firstMatch.tap()
        XCTAssertTrue(app.buttons["chatDetails"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["chatDetails"].label.contains("Zoë García"))
    }

    @MainActor func testCancelDiscardsTheSearchAndReturnOpensAnExistingAddress() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demo-roster"]
        app.isolateMessageStorage()
        app.launch()

        let compose = app.buttons["newConversation"], field = app.textFields["newChatAddress"]
        XCTAssertTrue(app.buttons["chat.alex@preview.local"].waitForExistence(timeout: 15))
        compose.tap()
        field.tap()
        field.typeText("river@preview.local")
        let contact = app.buttons["startChat"]
        XCTAssertTrue(contact.waitForExistence(timeout: 4))
        XCTAssertTrue(contact.label.contains("Zoë García"))
        app.buttons["Cancel"].tap()
        XCTAssertFalse(app.buttons["chat.river@preview.local"].exists)
        compose.tap()
        XCTAssertTrue(app.buttons["newGroup"].waitForExistence(timeout: 4))
        field.tap()
        field.typeText("ALEX@PREVIEW.LOCAL\n")
        XCTAssertTrue(app.buttons["chatDetails"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["chatDetails"].label.contains("Alex"))
    }
}

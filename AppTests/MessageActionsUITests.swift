import XCTest

// `-demo-unreadable` adds two placeholders after the sample messages: an own send from another device that did not
// encrypt for this one, and an incoming message that could not be read.
final class MessageActionsUITests: XCTestCase {
    @MainActor func testComposeEditUnsendStarFilterAndSelectText() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demo-unreadable"]
        app.isolateMessageStorage()
        app.launch()

        XCTContext.runActivity(named: "Icon-only compose control") { _ in
            let compose = app.buttons["newConversation"]
            XCTAssertTrue(compose.waitForExistence(timeout: 15))
            XCTAssertFalse(app.staticTexts["New conversation"].exists)
            XCTAssertLessThanOrEqual(compose.frame.width, 68)
            // A native bottom-bar item reports its glyph frame (36pt); its glass hit area is the full 44pt+ bar height.
            XCTAssertGreaterThanOrEqual(compose.frame.height, 36)
            capture(app, "Centered compose control")
        }
        let incomingUnreadable = "Couldn't read this message"
        let row = app.buttons["chat.alex@preview.local"]
        XCTAssertTrue(row.label.contains(incomingUnreadable), "the newest message is the unreadable one: \(row.label)")
        capture(app, "Chat list preview")
        app.staticTexts["Alex"].tap()
        // The attach button is part of the first composer frame; it never waits for a connection.
        XCTAssertTrue(app.buttons["attachFile"].waitForExistence(timeout: 1))
        let input = app.textFields["messageComposer"].exists ? app.textFields["messageComposer"] : app.textViews["messageComposer"]
        let send = app.buttons["sendMessage"]

        XCTContext.runActivity(named: "A placeholder has nothing to reply to") { _ in
            let placeholder = app.textViews.containing(NSPredicate(format: "value == %@", incomingUnreadable)).firstMatch
            XCTAssertTrue(placeholder.waitForExistence(timeout: 10))
            let start = placeholder.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 110, dy: 0)))
            XCTAssertFalse(app.buttons["cancelReply"].waitForExistence(timeout: 1), "Swiping a placeholder must not start a reply")
            XCTAssertTrue(app.buttons["attachFile"].exists, "The swipe stays in the chat")
        }

        let original = "That sounds perfect. Around ten?"
        let outgoing = app.textViews.containing(NSPredicate(format: "value == %@", original)).matching(NSPredicate(format: "label BEGINSWITH %@", "You:")).firstMatch
        XCTAssertTrue(outgoing.waitForExistence(timeout: 10))
        let originalWidth = outgoing.frame.width
        let edited = app.textViews.containing(NSPredicate(format: "value == %@", original + " Sharp.")).firstMatch

        XCTContext.runActivity(named: "Edit: the composer takes the text, the send circle saves, the bubble updates in place") { _ in
            outgoing.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
            let edit = app.buttons["Edit"]
            XCTAssertTrue(edit.waitForExistence(timeout: 5))
            edit.tap()
            XCTAssertTrue(app.staticTexts["Editing message"].waitForExistence(timeout: 5))
            XCTAssertTrue(input.waitForExistence(timeout: 5))
            XCTAssertEqual(input.value as? String, original)
            XCTAssertFalse(send.isEnabled, "an unchanged text has nothing to save")
            input.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
            input.typeText(" Sharp.")
            XCTAssertTrue(send.isEnabled)
            send.tap()
            XCTAssertTrue(edited.waitForExistence(timeout: 10))
            XCTAssertTrue(edited.label.contains("edited"))
            XCTAssertFalse(app.staticTexts["Editing message"].exists)
            XCTAssertFalse(app.textViews.containing(NSPredicate(format: "value == %@", original)).firstMatch.exists, "an edit never adds a bubble")
            capture(app, "Edited bubble")
        }

        XCTContext.runActivity(named: "Unsend: confirmation first, then a quiet placeholder with no reaction row and no text actions") { _ in
            edited.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
            let unsend = app.buttons["Unsend"]
            XCTAssertTrue(unsend.waitForExistence(timeout: 5))
            unsend.tap()
            let confirm = app.sheets.buttons["Unsend"].exists ? app.sheets.buttons["Unsend"] : app.buttons["Unsend"]
            XCTAssertTrue(confirm.waitForExistence(timeout: 5) && confirm.frame.insetBy(dx: -80, dy: -80).intersects(edited.frame), "asked beside its message")
            confirm.tap()
            let placeholder = app.textViews.containing(NSPredicate(format: "value == %@", "You unsent a message")).firstMatch
            XCTAssertTrue(placeholder.waitForExistence(timeout: 10))
            XCTAssertLessThanOrEqual(placeholder.frame.width, max(originalWidth, 240) + 1)
            capture(app, "Unsent bubble")
            placeholder.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
            XCTAssertTrue(app.buttons["Star message"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["Edit"].exists)
            XCTAssertFalse(app.buttons["Copy"].exists)
            app.buttons["Dismiss"].firstMatch.tap()
            XCTAssertTrue(app.buttons["Star message"].waitForNonExistence(timeout: 5))
        }

        let marker = "A small detail \(UUID().uuidString.prefix(4))"
        let message = app.textViews.containing(NSPredicate(format: "value == %@", marker)).firstMatch
        XCTContext.runActivity(named: "Send empties the field, keeps the keyboard, and the send circle keeps its frame") { _ in
            input.tap()
            input.typeText(marker)
            let enabledFrame = send.frame
            XCTAssertGreaterThanOrEqual(enabledFrame.width, 44)
            XCTAssertGreaterThanOrEqual(enabledFrame.height, 44)
            capture(app, "Centered send enabled")
            send.tap()
            XCTAssertTrue(message.waitForExistence(timeout: 5))
            XCTAssertEqual(send.frame, enabledFrame)
            XCTAssertFalse(send.isEnabled)
            // An empty field reports its prompt as its value.
            XCTAssertEqual(input.value as? String, "Message")
            XCTAssertTrue(app.keyboards.firstMatch.exists)
            capture(app, "Centered send disabled after sending")
        }

        XCTContext.runActivity(named: "Bubble-only actions, a disabled reaction row, and a star that keeps the width") { _ in
            let widthBefore = message.frame.width
            // The opposite side of an outgoing bubble is not a message interaction target.
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 24, dy: message.frame.midY)).press(forDuration: 1)
            XCTAssertFalse(app.buttons["Star message"].exists)
            // The message body opens the same bubble-only actions as its footer.
            message.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
            XCTAssertTrue(app.buttons["Star message"].waitForExistence(timeout: 5))
            // Sample messages cannot be reacted to: the row stays visible, disabled, with the reason under it.
            XCTAssertTrue(app.staticTexts["reactionUnavailableReason"].exists)
            XCTAssertTrue(app.buttons["👍"].exists)
            XCTAssertFalse(app.buttons["👍"].isEnabled)
            capture(app, "Message actions overlay")
            app.buttons["Star message"].tap()
            XCTAssertTrue(message.waitForExistence(timeout: 5))
            XCTAssertEqual(message.frame.width, widthBefore, accuracy: 1)
            XCTAssertTrue(message.label.contains("starred"))
            capture(app, "Star inside bubble footer")
        }

        XCTContext.runActivity(named: "The starred filter lists only starred messages") { _ in
            let unstarred = app.textViews.containing(NSPredicate(format: "value == %@", "See you there!")).firstMatch
            XCTAssertTrue(unstarred.exists)
            app.openConversationOptions()
            app.buttons["Starred messages"].tap()
            let showAll = app.buttons["Show all"]
            XCTAssertTrue(showAll.waitForExistence(timeout: 3))
            XCTAssertTrue(message.waitForExistence(timeout: 5))
            XCTAssertTrue(message.label.contains("starred"))
            XCTAssertFalse(unstarred.exists)
            showAll.tap()
            XCTAssertTrue(unstarred.waitForExistence(timeout: 5))
        }

        XCTContext.runActivity(named: "Select text hands over to native selection") { _ in
            message.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
            XCTAssertTrue(app.buttons["Select text"].waitForExistence(timeout: 5))
            app.buttons["Select text"].tap()
            XCTAssertTrue(app.menuItems["Copy"].waitForExistence(timeout: 5) || app.buttons["Copy"].exists)
            capture(app, "Explicit native text selection")
        }
    }

    // `-demo-reactions` records reactions on sample messages locally, so the sheet's pick reaches a bubble.
    @MainActor func testEmojiSheetReactsAndClosesTheMenu() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demo-reactions"]
        app.isolateMessageStorage()
        app.launch()
        let chat = app.buttons["chat.alex@preview.local"]
        XCTAssertTrue(chat.waitForExistence(timeout: 15))
        chat.tap()
        let message = app.textViews.containing(NSPredicate(format: "value == %@", "See you there!")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        let sheet = app.otherElements["emojiPickerSheet"]

        XCTContext.runActivity(named: "More opens the sheet over the menu; a searched emoji reacts and closes both") { _ in
            openEmojiSheet(app, on: message)
            XCTAssertTrue(sheet.buttons["Smileys & People"].exists, "The category toolbar")
            let search = app.searchFields["emojiPickerSearch"]
            XCTAssertTrue(search.exists)
            search.tap()
            search.typeText("rocket")
            let rocket = sheet.cells["🚀"]
            XCTAssertTrue(rocket.waitForExistence(timeout: 5))
            XCTAssertEqual(rocket.label, "rocket")
            capture(app, "Emoji sheet search")
            rocket.tap()
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.buttons["Star message"].waitForNonExistence(timeout: 5), "The message menu closes with the sheet")
            let reacted = NSPredicate(format: "label CONTAINS %@", "1 rocket reaction, including you")
            wait(for: [XCTNSPredicateExpectation(predicate: reacted, object: message)], timeout: 10)
        }

        editQuickReactions(app, on: message)

        XCTContext.runActivity(named: "Swiping the sheet away closes the menu without reacting") { _ in
            openEmojiSheet(app, on: message)
            XCTAssertTrue(sheet.staticTexts["On this message"].exists)
            XCTAssertTrue(sheet.staticTexts["Recently used"].exists)
            XCTAssertEqual(sheet.cells["🚀"].firstMatch.label, "Remove rocket reaction", "A tap would take the reaction back")
            capture(app, "Emoji sheet sections")
            let grabber = sheet.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 8))
            grabber.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1)))
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.buttons["Star message"].waitForNonExistence(timeout: 5))
            XCTAssertTrue(message.label.contains("1 rocket reaction, including you"))
        }

        XCTContext.runActivity(named: "Holding an emoji opens its skin tones; dragging onto one and letting go reacts with it") { _ in
            openEmojiSheet(app, on: message)
            let search = app.searchFields["emojiPickerSearch"]
            XCTAssertTrue(search.waitForExistence(timeout: 5))
            search.tap()
            search.typeText("👋")
            let wave = sheet.cells["👋"]
            XCTAssertTrue(wave.waitForExistence(timeout: 5))
            // The tones open in a capsule of 44-point options above the cell, held 8 points inside the sheet's edge.
            let frame = wave.frame
            let left = min(max(frame.midX - (8 + 6 * 44) / 2, 8), app.frame.width - 8 - (8 + 6 * 44))
            let target = CGVector(dx: left + 4 + 4.5 * 44 - frame.midX, dy: -(frame.height / 2 + 34))
            let start = wave.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.8, thenDragTo: start.withOffset(target))
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
            let toned = NSPredicate(format: "label CONTAINS %@", "1 waving hand: medium-dark skin tone reaction, including you")
            wait(for: [XCTNSPredicateExpectation(predicate: toned, object: message)], timeout: 10)
        }
    }

    // Ends on the default set, which the other tests' strips assume.
    @MainActor private func editQuickReactions(_ app: XCUIApplication, on message: XCUIElement) {
        XCTContext.runActivity(named: "The cog edits the quick reactions; Done saves them for the next menu") { _ in
            openEmojiSheet(app, on: message)
            let editor = openQuickReactionsEditor(app)
            // A run that stopped before restoring the defaults cannot leave its set to this one.
            app.navigationBars["Quick reactions"].buttons["Reset"].tap()
            replaceFirstQuickReaction(app, in: editor, searching: "rocket", with: "🚀")
            app.navigationBars["Quick reactions"].buttons["Done"].tap()
            XCTAssertTrue(editor.waitForNonExistence(timeout: 5))
            closeEmojiSheet(app)
            message.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
            let strip = app.otherElements["reactionStrip"]
            XCTAssertTrue(strip.waitForExistence(timeout: 5))
            XCTAssertEqual(strip.buttons.element(boundBy: 0).identifier, "🚀")
            XCTAssertEqual(strip.buttons.element(boundBy: 1).identifier, "👍")
            capture(app, "Edited quick reactions")
        }

        XCTContext.runActivity(named: "Reset and Done put the default quick reactions back") { _ in
            app.buttons["moreReactions"].tap()
            let editor = openQuickReactionsEditor(app)
            XCTAssertEqual(editor.buttons.element(boundBy: 0).identifier, "🚀", "The editor starts from the saved set")
            app.navigationBars["Quick reactions"].buttons["Reset"].tap()
            XCTAssertTrue(editor.buttons["❤️"].waitForExistence(timeout: 2))
            app.navigationBars["Quick reactions"].buttons["Done"].tap()
            XCTAssertTrue(editor.waitForNonExistence(timeout: 5))
            closeEmojiSheet(app)
        }
    }

    @MainActor private func openQuickReactionsEditor(_ app: XCUIApplication) -> XCUIElement {
        let cog = app.buttons["editQuickReactions"]
        XCTAssertTrue(cog.waitForExistence(timeout: 5))
        XCTAssertEqual(cog.label, "Edit quick reactions")
        cog.tap()
        let editor = app.otherElements["quickReactionsEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertTrue(editor.staticTexts["Tap an emoji to replace it."].exists)
        return editor
    }

    @MainActor private func replaceFirstQuickReaction(_ app: XCUIApplication, in editor: XCUIElement, searching query: String, with emoji: String) {
        let first = editor.buttons["❤️"]
        XCTAssertTrue(first.waitForExistence(timeout: 2))
        XCTAssertEqual(first.label, "Replace heart")
        first.tap()
        let search = app.searchFields["emojiPickerSearch"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["editQuickReactions"].exists, "The editor's picker cannot open another editor")
        XCTAssertFalse(app.staticTexts["On this message"].exists)
        search.tap()
        search.typeText(query)
        let pick = app.cells[emoji].firstMatch
        XCTAssertTrue(pick.waitForExistence(timeout: 5))
        pick.tap()
        XCTAssertTrue(editor.buttons[emoji].waitForExistence(timeout: 5))
        XCTAssertEqual(editor.buttons.element(boundBy: 0).identifier, emoji)
        XCTAssertFalse(editor.buttons["❤️"].exists)
        capture(app, "Quick reactions editor")
    }

    @MainActor private func closeEmojiSheet(_ app: XCUIApplication) {
        let sheet = app.otherElements["emojiPickerSheet"]
        let grabber = sheet.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: 8))
        grabber.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1)))
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Star message"].waitForNonExistence(timeout: 5))
    }

    @MainActor private func openEmojiSheet(_ app: XCUIApplication, on message: XCUIElement) {
        message.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1)
        let more = app.buttons["moreReactions"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        more.tap()
        XCTAssertTrue(app.otherElements["emojiPickerSheet"].waitForExistence(timeout: 5))
    }
}

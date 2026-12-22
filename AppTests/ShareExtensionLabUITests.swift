import XCTest

// Uses the app's primary storage because the extension opens the App Group store: run it only on a disposable
// simulator with disposable lab accounts, two echo peers and the lab CA installed as a trust anchor (the extension
// has no test CA of its own).
final class ShareExtensionLabUITests: XCTestCase {
    // Skips unless the lab is exported.
    @MainActor private func lab() throws -> (XCUIApplication, [String]) {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        guard env["XMPP_SHARE_LAB"] == "1", let user = env["HAUS_LAB_USERNAME"], let password = env["HAUS_LAB_PASSWORD"],
              let peer = env["XMPP_OMEMO_PEER"], let second = env["XMPP_SECOND_PEER"] else {
            throw XCTSkip("Requires XMPP_SHARE_LAB=1, a disposable simulator, lab accounts and two echo peers")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-lab-ui-test"]
        app.launchEnvironment = ["HAUS_LAB_USERNAME": user, "HAUS_LAB_PASSWORD": password]
        for key in ["HAUS_LAB_HOST", "HAUS_LAB_CA_DER"] { if let value = env[key] { app.launchEnvironment[key] = value } }
        return (app, [peer, second])
    }

    // Each send also donates the chat for share-sheet suggestions.
    @MainActor func test1PrepareTrustedChats() throws {
        let (app, peers) = try lab()
        app.launch()
        app.connectToLab()
        app.returnToChats()
        for peer in peers {
            let known = app.buttons["chat.\(peer)"]
            if known.exists { known.tap() } else { app.startChat(with: peer) }
            let first = "Share setup \(UUID().uuidString.prefix(6))"
            send(first, in: app)
            app.openEncryptionDetails()
            app.waitForTrustedDevices()
            app.closeEncryptionDetails()
            wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 2"),
                                                 object: app.textViews.containing(NSPredicate(format: "value == %@", first)))], timeout: 40)
            app.navigationBars.buttons["BackButton"].tap()
        }
        capture(XCUIScreen.main, "Chats before sharing")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.waitForBackground())
    }

    // Sent from the extension while the app is in the background.
    @MainActor func test2ShareLinkFromSafari() throws {
        let (_, peers) = try lab()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.terminate()
        safari.open(URL(string: "https://example.org/haus-share-test")!)
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 20))
        // The page loads behind the bars; the share sheet only needs its address.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 2))
        openShareSheet(in: safari)
        let sheet = chooseHaus(in: safari)
        capture(XCUIScreen.main, "Safari share: picker")
        sheet.chat(peers[0]).tap()
        sheet.next.tap()
        XCTAssertTrue(sheet.text.waitForExistence(timeout: 5))
        XCTAssertTrue((sheet.text.value as? String)?.contains("example.org/haus-share-test") == true, "the link is the message")
        capture(XCUIScreen.main, "Safari share: message")
        sheet.send.tap()
        sheet.waitUntilSent()
    }

    // Each chat gets three files and the caption as its own message.
    @MainActor func test3SharePhotosAndVideoToTwoChats() throws {
        let (_, peers) = try lab()
        let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        photos.terminate()
        photos.launch()
        let welcome = photos.buttons["Continue"]
        if welcome.waitForExistence(timeout: 4) { welcome.tap() }
        let select = photos.buttons["Select"]
        XCTAssertTrue(select.waitForExistence(timeout: 10))
        select.tap()
        // The library's newest three: the synthetic HEIC, JPEG and video the simulator was given.
        let tiles = photos.images.matching(identifier: "PXGGridLayout-Info").allElementsBoundByIndex.map(\.frame)
            .filter { $0.width > 40 }.sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
        XCTAssertGreaterThanOrEqual(tiles.count, 3)
        let origin = photos.coordinate(withNormalizedOffset: .zero)
        for tile in tiles.suffix(3) { origin.withOffset(CGVector(dx: tile.midX, dy: tile.midY)).tap() }
        capture(XCUIScreen.main, "Photos: three selected")
        openShareSheet(in: photos)
        let sheet = chooseHaus(in: photos)
        for peer in peers { sheet.chat(peer).tap() }
        capture(XCUIScreen.main, "Photos share: two chats picked")
        sheet.next.tap()
        XCTAssertTrue(sheet.caption.waitForExistence(timeout: 10))
        sheet.caption.tap()
        sheet.caption.typeText("Three from the lab")
        capture(XCUIScreen.main, "Photos share: approval with caption")
        sheet.sendMedia.tap()
        sheet.waitUntilSent(timeout: 60)
    }

    // Shared by reference, read through a file coordinator and sent as it is.
    @MainActor func test4ShareFileFromFiles() throws {
        let (_, peers) = try lab()
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.terminate()
        files.launch()
        let browse = files.buttons["Browse"].firstMatch
        XCTAssertTrue(browse.waitForExistence(timeout: 10))
        browse.tap()
        let onDevice = files.descendants(matching: .any).matching(NSPredicate(format: "label == 'On My iPhone'")).firstMatch
        if !onDevice.waitForExistence(timeout: 5) { browse.tap() }
        XCTAssertTrue(onDevice.waitForExistence(timeout: 5))
        onDevice.tap()
        let document = files.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Synthetic report'")).firstMatch
        XCTAssertTrue(document.waitForExistence(timeout: 10))
        document.press(forDuration: 1.2)
        let share = files.buttons["Share"]
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        share.tap()
        capture(XCUIScreen.main, "Files: share sheet")
        let sheet = chooseHaus(in: files)
        sheet.chat(peers[1]).tap()
        sheet.next.tap()
        XCTAssertTrue(sheet.send.waitForExistence(timeout: 10))
        capture(XCUIScreen.main, "Files share: approval")
        sheet.send.tap()
        sheet.waitUntilSent(timeout: 60)
    }

    // `-haus-share-queue-only` stands in for a busy lease.
    @MainActor func test5QueuedShareSendsWhenTheAppOpens() throws {
        let (app, peers) = try lab()
        app.launchArguments.append("-haus-share-queue-only")
        app.launch()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.waitForBackground())
        let marker = "https://example.org/queued-\(UUID().uuidString.prefix(6))"
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.terminate()
        safari.open(URL(string: marker)!)
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 20))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 2))
        openShareSheet(in: safari)
        let sheet = chooseHaus(in: safari)
        sheet.chat(peers[1]).tap()
        sheet.next.tap()
        XCTAssertTrue(sheet.send.waitForExistence(timeout: 5))
        sheet.send.tap()
        sheet.waitForResult(peers[1], "Queued", timeout: 20)
        capture(XCUIScreen.main, "Queued share")
        sheet.done.tap()
        // The app in front: its connection drains the outbox, and the peer's echo proves it decrypted the link.
        app.terminate()
        app.launchArguments.removeAll { $0 == "-haus-share-queue-only" }
        app.launch()
        let chat = app.buttons["chat.\(peers[1])"]
        for _ in 0..<4 where !chat.waitForExistence(timeout: 3) { app.returnToChats() }
        chat.tap()
        let newest = app.buttons["jumpToNewest"]
        if newest.waitForExistence(timeout: 2) { newest.tap() }
        let bubbles = app.textViews.containing(NSPredicate(format: "value CONTAINS %@", marker))
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 2"), object: bubbles)], timeout: 40)
        capture(XCUIScreen.main, "Queued share sent by the app")
        app.navigationBars.buttons["BackButton"].tap()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.waitForBackground())
    }

    // Picking the suggestion opens the extension on the approval for that chat, with no picker before or behind it.
    @MainActor func test6SuggestedChatOpensTheApproval() throws {
        let (_, peers) = try lab()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.terminate()
        safari.open(URL(string: "https://example.org/suggested")!)
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 20))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 2))
        openShareSheet(in: safari)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 2))
        capture(XCUIScreen.main, "Share sheet with suggestions")
        let name = String(peers[0].prefix { $0 != "@" })
        let suggestion = safari.collectionViews.cells.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        guard suggestion.waitForExistence(timeout: 5) else {
            throw XCTSkip("The simulator's share sheet showed no conversation suggestion for \(name)")
        }
        suggestion.tap()
        let sheet = ShareSheet(host: safari)
        XCTAssertTrue(sheet.send.waitForExistence(timeout: 15), "the suggestion opens the approval")
        XCTAssertTrue(safari.staticTexts["Sending to \(name)"].exists, "for the suggested chat")
        XCTAssertTrue(safari.buttons["Cancel"].exists, "with no chats to go back to")
        capture(XCUIScreen.main, "Suggested chat")
        sheet.send.tap()
        sheet.waitUntilSent()
    }

    // Nothing is sent. Rerun after `simctl ui <udid> appearance dark` and `content_size accessibility-extra-large` for
    // the screenshots.
    @MainActor func test7PickerAndApprovalAccessibility() throws {
        let (_, peers) = try lab()
        let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        photos.terminate()
        photos.launch()
        let select = photos.buttons["Select"]
        XCTAssertTrue(select.waitForExistence(timeout: 10))
        select.tap()
        let tiles = photos.images.matching(identifier: "PXGGridLayout-Info").allElementsBoundByIndex.map(\.frame)
            .filter { $0.width > 40 }.sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
        let origin = photos.coordinate(withNormalizedOffset: .zero)
        for tile in tiles.suffix(2) { origin.withOffset(CGVector(dx: tile.midX, dy: tile.midY)).tap() }
        openShareSheet(in: photos)
        let sheet = chooseHaus(in: photos)
        let row = sheet.chat(peers[0])
        XCTAssertEqual(row.label, String(peers[0].prefix { $0 != "@" }) + ", encrypted", "VoiceOver reads the name and the stored state")
        XCTAssertGreaterThanOrEqual(row.frame.height, 44)
        capture(XCUIScreen.main, "Picker")
        row.tap()
        XCTAssertTrue(row.isSelected, "the row reports its selection")
        XCTAssertEqual(sheet.next.label, "Next")
        XCTAssertGreaterThanOrEqual(min(sheet.next.frame.width, sheet.next.frame.height), 44)
        capture(XCUIScreen.main, "Picker with a chat chosen")
        sheet.next.tap()
        XCTAssertTrue(sheet.sendMedia.waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(min(sheet.sendMedia.frame.width, sheet.sendMedia.frame.height), 44)
        capture(XCUIScreen.main, "Approval")
        photos.buttons["approvalCancel"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(row.isSelected, "going back keeps the chats picked")
        let cancel = photos.navigationBars["Send to"].buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
    }

    // On by default; off deletes the donations.
    @MainActor func test8SuggestionsSwitch() throws {
        let (app, _) = try lab()
        app.launch()
        app.openSettingsPage("privacyRow")
        let toggle = app.switches["shareSuggestions"]
        for _ in 0..<6 where !toggle.isHittable { app.swipeUp() }
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1", "on by default")
        XCTAssertTrue(toggle.label.contains("Suggest chats in Share Sheet"))
        capture(XCUIScreen.main, "Settings: suggestions on")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '0'"), object: toggle)], timeout: 10)
        capture(XCUIScreen.main, "Settings: suggestions off")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: toggle)], timeout: 10)
        app.returnToChats()
        XCUIDevice.shared.press(.home)
    }

    // MARK: Steps

    @MainActor private func send(_ text: String, in app: XCUIApplication) {
        let input = app.messageComposer
        input.tap()
        input.typeText(text)
        app.buttons["sendMessage"].tap()
    }

    // The share button sits in Safari's toolbar, or behind the page menu ("…") in the compact layout.
    @MainActor private func openShareSheet(in host: XCUIApplication) {
        let share = host.buttons.matching(NSPredicate(format: "label == 'Share' OR identifier == 'ShareButton'")).firstMatch
        if share.waitForExistence(timeout: 3), share.isHittable { share.tap(); return }
        // "More" holds Share when the toolbar shows both it and the page menu.
        let more = host.buttons.matching(NSPredicate(format: "label == 'More' OR identifier IN {'MoreButton', 'MoreMenuButton'}")).firstMatch
        let menu = more.waitForExistence(timeout: 3)
            ? more : host.buttons.matching(NSPredicate(format: "label IN {'Page Menu', 'Tab Menu'} OR identifier == 'PageMenuButton'")).firstMatch
        if menu.waitForExistence(timeout: 3) { menu.tap() }
        else { host.coordinate(withNormalizedOffset: CGVector(dx: 0.855, dy: 0.933)).tap() }
        if !share.waitForExistence(timeout: 5) { print(host.debugDescription) }
        XCTAssertTrue(share.waitForExistence(timeout: 1), "Safari offers Share")
        share.tap()
    }

    @MainActor private func chooseHaus(in host: XCUIApplication) -> ShareSheet {
        let haus = host.collectionViews.cells.matching(NSPredicate(format: "label == 'Haus Dev'")).firstMatch
        let row = host.collectionViews.firstMatch
        for _ in 0..<4 where !(haus.exists && haus.isHittable) {
            if haus.exists { break }
            row.swipeLeft()
        }
        XCTAssertTrue(haus.waitForExistence(timeout: 10), "the share sheet offers Haus Dev")
        haus.tap()
        let sheet = ShareSheet(host: host)
        // Photos exports a video before it opens the extension.
        XCTAssertTrue(sheet.anyChat.waitForExistence(timeout: 60), "the extension lists chats")
        return sheet
    }

    @MainActor struct ShareSheet {
        let host: XCUIApplication
        func chat(_ id: String) -> XCUIElement { host.descendants(matching: .any)["shareChat.\(id)"] }
        var anyChat: XCUIElement { host.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'shareChat.'")).firstMatch }
        var next: XCUIElement { host.buttons["shareNext"] }
        var send: XCUIElement { host.buttons["shareSend"] }
        var sendMedia: XCUIElement { host.buttons["approvalSend"] }
        var caption: XCUIElement { host.descendants(matching: .any)["approvalCaption"] }
        var done: XCUIElement { host.buttons["shareDone"] }
        var text: XCUIElement {
            let field = host.textFields["shareText"]
            return field.exists ? field : host.textViews["shareText"]
        }
        // The sheet closes by itself only once the server has everything; any other outcome stays with a Done button.
        func waitUntilSent(timeout: TimeInterval = 40) {
            let screen = host.buttons.matching(NSPredicate(format: "identifier IN {'shareSend', 'approvalSend', 'shareStop', 'shareDone'}"))
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 0"), object: screen)
            XCTAssertEqual(XCTWaiter().wait(for: [closed], timeout: timeout), .completed, "the sheet did not close")
        }
        func result(_ id: String) -> XCUIElement { host.descendants(matching: .any)["shareResult.\(id)"] }
        func waitForResult(_ id: String, _ value: String, timeout: TimeInterval = 40) {
            let row = result(id)
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: row)
            XCTAssertEqual(XCTWaiter().wait(for: [reached], timeout: timeout), .completed, "\(id): \(String(describing: row.value))")
        }
    }
}

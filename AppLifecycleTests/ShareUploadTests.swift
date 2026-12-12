import MessagingCore
import XCTest
@testable import HausXMPP

// What the share sheet shows of its files' uploads: the Mac app's progress reaches the extension, and the card names
// only this account's files of this share, clearing a bar only when that file ends.
@MainActor
final class ShareUploadTests: XCTestCase {
    private let alice = "alice@example.org"

    func testTheMacAppsUploadReachesTheShareExtensionAndEnds() {
        let messageID = UUID().uuidString
        let app = UploadBeacon.Publisher(), sheet = UploadBeacon.Reader()
        defer { sheet.stop() }
        XCTAssertNil(sheet.read(account: alice, messageID: messageID), "nothing published")
        app.publish(account: alice, messageID: messageID, attempt: "https://upload.example.org/a", fraction: 0.42)
        let first = sheet.read(account: alice, messageID: messageID)
        XCTAssertEqual(first?.fraction, 0.42)
        XCTAssertEqual(first?.messageID, messageID)
        XCTAssertNil(sheet.read(account: "bob@example.org", messageID: messageID), "another account's message is another name")

        app.publish(account: alice, messageID: messageID, attempt: "https://upload.example.org/b", fraction: 0.1)
        let retry = sheet.read(account: alice, messageID: messageID)
        XCTAssertEqual(retry?.fraction, 0.1)
        XCTAssertNotEqual(retry?.slot, first?.slot, "a new slot is a new attempt")

        app.publish(account: alice, messageID: messageID, attempt: "https://upload.example.org/b", fraction: nil)
        let ended = sheet.read(account: alice, messageID: messageID)
        XCTAssertNotNil(ended)
        XCTAssertNil(ended?.fraction, "the end outlives the app's registration while the sheet holds one")
        XCTAssertNil(UploadBeacon.reading(UploadBeacon.state(attempt: "a", fraction: 0.5) & ~0xFFFF_FFFF, account: alice, messageID: messageID))
    }

    func testTheCardShowsWhichFileUploadsAndClearsOnlyWhenItEnds() {
        let model = ShareModel()
        model.accountID = alice
        let files = ["f1", "f2"]
        func report(_ id: String, _ fraction: Double?, account: String? = nil) -> ShareUploadProgress {
            ShareUploadProgress(accountID: account ?? alice, messageID: id, slot: "s", fraction: fraction)
        }
        model.showUpload(report("f1", 0.3, account: "bob@example.org"), of: files)
        model.showUpload(report("t1", 0.3), of: files)
        XCTAssertNil(model.uploading, "another account's file, or a message outside this share's files")

        model.showUpload(report("f1", 0.3), of: files)
        XCTAssertEqual(model.uploading?.text, "Uploading · 30%")
        XCTAssertEqual(model.uploadPosition, "1 of 2")
        model.showUpload(report("f2", 0.05), of: files)
        model.showUpload(report("f1", nil), of: files)
        XCTAssertEqual(model.uploading?.text, "Uploading · 5%", "an earlier file's end leaves the current bar")
        XCTAssertEqual(model.uploadPosition, "2 of 2")
        model.showUpload(report("f2", nil), of: files)
        XCTAssertNil(model.uploading)
        XCTAssertNil(model.uploadPosition)
    }
}

import XCTest
import CryptoKit
@testable import HausXMPP

// The app pre-scales a verified avatar once; the extension only reads bytes.
@MainActor final class AvatarNotificationImageTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "avatar-notification-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func hash(_ data: Data) -> String { Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    func testNonHashNamesAndUndecodableAvatarsNeverProduceAFile() throws {
        let root = try root(), account = "me@example.org"
        XCTAssertFalse(AvatarStore.saveNotificationImage(root: root, account: account, hash: "../../secret"))
        XCTAssertNil(AvatarStore.notificationImageData(root: root, account: account, hash: "../messages.sqlite"))
        let junk = Data("not an image".utf8), junkHash = hash(junk)
        try AvatarStore.save(junk, root: root, account: account, hash: junkHash)
        XCTAssertFalse(AvatarStore.saveNotificationImage(root: root, account: account, hash: junkHash))
        XCTAssertNil(AvatarStore.notificationImageData(root: root, account: account, hash: junkHash))
    }
}

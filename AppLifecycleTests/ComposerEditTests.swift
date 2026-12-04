import CoreGraphics
import ImageIO
import MessagingCore
import UniformTypeIdentifiers
import XCTest
@testable import HausXMPP

// Tray items keep their originals in a folder of the test's own, so each test can see exactly which files remain.
@MainActor final class ComposerEditTests: XCTestCase {
    private final class Host: ComposerIntakeHost {
        var accountID = "alice@example.org"
        var attachmentLimit = 10 << 20
    }

    private let folder = FileManager.default.temporaryDirectory.appending(path: "composer-edit-\(UUID())", directoryHint: .isDirectory)
    private var store: MediaSourceStore { MediaSourceStore(folder: folder) }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func kept() throws -> [String] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder.path)
    }

    // Two photos with originals of their own and a plain file between them.
    private func fill(_ state: ComposerState, host: Host) async throws {
        let store = store
        let photos = try [Self.photo(width: 120, height: 80), Self.photo(width: 60, height: 90)].map { data in
            let source = try store.keep(try XCTUnwrap(data), kind: .image, name: "photo", fileExtension: "jpg")
            return MediaApprovalItem(.picked(PickedOriginal(source)))
        }
        let notes = PreparedAttachment(data: Data("notes".utf8), name: "notes.txt", mediaType: "text/plain", width: nil, height: nil)
        let plain = MediaApprovalItem(.prepared(notes))
        let outcome = await ComposerIntake().fill(state, with: [photos[0], plain, photos[1]], host: host)
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(state.tray.count, 3)
        XCTAssertEqual(try kept().count, 2)
    }

    // Every edit starts from the original, so undoing one gives the whole picture back.
    func testAnotherEditIsMadeFromTheOriginalInItsPlace() async throws {
        let host = Host(), state = ComposerState()
        try await fill(state, host: host)
        let before = state.tray
        XCTAssertEqual([before[0].prepared.width, before[0].prepared.height], [120, 80])

        var items = before.map(\.item)
        let edit = MediaEdit.image(ImageEdit(quarterTurns: 1, crop: CGRect(x: 0, y: 0, width: 1, height: 0.5)))
        items[0].edit = edit
        _ = await ComposerIntake().fill(state, with: items, host: host)
        XCTAssertEqual(state.tray.map(\.id), before.map(\.id))
        XCTAssertEqual([state.tray[0].prepared.width, state.tray[0].prepared.height], [80, 60])
        XCTAssertEqual(state.tray[0].picked.edit, edit)
        XCTAssertEqual(state.tray[2].prepared.data, before[2].prepared.data)

        items = state.tray.map(\.item)
        items[0].edit = nil
        _ = await ComposerIntake().fill(state, with: items, host: host)
        XCTAssertEqual([state.tray[0].prepared.width, state.tray[0].prepared.height], [120, 80])
        XCTAssertEqual(try kept().count, 2, "the originals outlive the edits")
    }

    func testRemovingAnItemDeletesItsOriginal() async throws {
        let host = Host(), state = ComposerState()
        try await fill(state, host: host)
        let removed = try XCTUnwrap(state.tray[0].picked.source?.fileURL)
        state.tray.removeAll { $0.id == state.tray[0].id }
        XCTAssertFalse(FileManager.default.fileExists(atPath: removed.path))
        XCTAssertEqual(try kept().count, 1, "the other photo's original stays")
    }

    // An account switch and a cleared composer both empty the tray.
    func testEmptyingTheTrayDeletesEveryOriginal() async throws {
        let host = Host(), state = ComposerState()
        try await fill(state, host: host)
        state.tray = []
        XCTAssertEqual(try kept(), [])
    }

    private static func photo(width: Int, height: Int) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { return nil }
        return AttachmentPreparer.jpegData(image, quality: 0.9)
    }
}

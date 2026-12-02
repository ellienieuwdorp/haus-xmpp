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
        var error: String?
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

    // Three picks: two photos with originals of their own and a plain file between them.
    private func fill(_ state: ComposerState, host: Host) async throws {
        let store = store, limit = host.attachmentLimit
        let photos = try [Self.photo(width: 120, height: 80), Self.photo(width: 60, height: 90)].map { try XCTUnwrap($0) }
        let first = PickedOriginal(try store.keep(photos[0], kind: .image, name: "photo", fileExtension: "jpg"))
        let second = PickedOriginal(try store.keep(photos[1], kind: .image, name: "photo", fileExtension: "jpg"))
        let plain = PickedMedia(PreparedAttachment(data: Data("notes".utf8), name: "notes.txt", mediaType: "text/plain", width: nil, height: nil))
        state.intake.add([{ try await first.prepare(keepingFirst: $0, limit: limit) }, { _ in plain },
                          { try await second.prepare(keepingFirst: $0, limit: limit) }], to: state, model: host)
        await state.intake.settled()
        XCTAssertEqual(state.tray.count, 3)
        XCTAssertEqual(try kept().count, 2)
    }

    func testAnEditReplacesTheFileInPlaceAndRevertRestoresTheOriginal() async throws {
        let host = Host(), state = ComposerState()
        try await fill(state, host: host)
        let order = state.tray.map(\.id), original = state.tray[0].prepared
        XCTAssertEqual([original.width, original.height], [120, 80])
        XCTAssertNil(state.tray[1].editable, "a plain file has nothing to edit")

        let edit = MediaEdit.image(ImageEdit(quarterTurns: 1, crop: CGRect(x: 0, y: 0, width: 1, height: 0.5)))
        state.intake.edit(order[0], to: edit, state: state, model: host)
        XCTAssertTrue(state.tray[0].reworking, "Send waits while the edit prepares")
        await state.intake.settled()
        XCTAssertEqual(state.tray.map(\.id), order, "the edited item keeps its place")
        XCTAssertEqual([state.tray[0].prepared.width, state.tray[0].prepared.height], [80, 60])
        XCTAssertFalse(state.tray[0].reworking)
        XCTAssertTrue(state.tray[0].isEdited)
        XCTAssertEqual(state.tray[0].editable?.edit, edit)
        XCTAssertFalse(state.tray[2].isEdited)

        state.intake.revert(order[0], state: state)
        XCTAssertEqual(state.tray[0].prepared.data, original.data)
        XCTAssertFalse(state.tray[0].isEdited)
        XCTAssertEqual(state.tray.map(\.id), order)
        XCTAssertNil(host.error)
    }

    // An edit that goes back to how the item came needs no new encode.
    func testAnEditBackToTheOriginalIsARevert() async throws {
        let host = Host(), state = ComposerState()
        try await fill(state, host: host)
        let id = state.tray[2].id, original = state.tray[2].prepared.data
        state.intake.edit(id, to: .image(ImageEdit(quarterTurns: 1)), state: state, model: host)
        await state.intake.settled()
        XCTAssertEqual([state.tray[2].prepared.width, state.tray[2].prepared.height], [90, 60])
        state.intake.edit(id, to: nil, state: state, model: host)
        XCTAssertFalse(state.tray[2].reworking)
        XCTAssertEqual(state.tray[2].prepared.data, original)
    }

    func testRemovingAnItemDeletesItsOriginal() async throws {
        let host = Host(), state = ComposerState()
        try await fill(state, host: host)
        let removed = try XCTUnwrap(state.tray[0].editable?.source.fileURL)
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

        try await fill(state, host: host)
        host.accountID = "bob@example.org"
        state.tray = []
        state.intake.reset()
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

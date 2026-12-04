import ImageIO
import MessageStore
import UniformTypeIdentifiers
import XCTest
@testable import HausXMPP

@MainActor final class OwnProfileTests: XCTestCase {
    // A 600 × 400 photo with a location, a camera and a comment.
    private func photo() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3)),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.6, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 52.1, kCGImagePropertyGPSLatitudeRef: "N",
                                    kCGImagePropertyGPSLongitude: 4.3, kCGImagePropertyGPSLongitudeRef: "E"]
        let properties: [CFString: Any] = [kCGImagePropertyGPSDictionary: gps, kCGImagePropertyOrientation: 6,
                                           kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "secret-comment"],
                                           kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "secret-camera"]]
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    func testAPublishedPictureIsASmallSquareWithoutLocationOrCamera() throws {
        let original = try photo()
        XCTAssertNotNil(try properties(original)[kCGImagePropertyGPSDictionary])
        let picture = try OwnPicture.prepare(original), published = try properties(picture.png)
        XCTAssertEqual([published[kCGImagePropertyPixelWidth] as? Int, published[kCGImagePropertyPixelHeight] as? Int, picture.side], [256, 256, 256])
        XCTAssertNil(published[kCGImagePropertyGPSDictionary])
        XCTAssertNil(published[kCGImagePropertyTIFFDictionary])
        XCTAssertNil(published[kCGImagePropertyOrientation])
        XCTAssertNil(picture.png.range(of: Data("secret".utf8)))
        XCTAssertLessThanOrEqual(picture.png.count, OwnPicture.maximumBytes)
        XCTAssertThrowsError(try OwnPicture.prepare(Data("not a picture".utf8)))
    }

    func testAChatWithAVerifiedAvatarShowsItsImage() async throws {
        let account = "synthetic@example.org", chat = "peer@example.org"
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try MessageStore(url: directory.appending(path: "messages.sqlite"))
        let hash = String(repeating: "a", count: 40)
        try await store.upsertChat(accountID: account, chatID: chat, title: "Peer")
        try await store.setAvatarHash(accountID: account, chatID: chat, hash: hash)
        try AvatarStore.save(OwnPicture.prepare(photo()).png, root: directory, account: account, hash: hash)
        let model = AppModel.synthetic(account: account)
        model.store = store
        model.storageRoot = directory
        await model.refresh()
        XCTAssertNotNil(model.avatar(for: chat))
        try await store.close()
    }
}

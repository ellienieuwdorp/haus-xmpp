import MessageStore
import XCTest
@testable import HausXMPP

@MainActor
final class LinkPreviewModelTests: XCTestCase {
    // A changed choice is what the next launch reads.
    func testLinkSettingsDefaultToFetchingAndTheInAppBrowserAndPersist() throws {
        let suite = "LinkPreviewModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = LinkSettings(defaults: defaults)
        XCTAssertTrue(settings.fetchPreviews)
        XCTAssertFalse(settings.openInSafari)
        settings.fetchPreviews = false
        settings.openInSafari = true
        let relaunched = LinkSettings(defaults: defaults)
        XCTAssertFalse(relaunched.fetchPreviews)
        XCTAssertTrue(relaunched.openInSafari)
    }

    // Known before first layout: the layout follows from the image's pixel size alone.
    func testCardVariantFollowsTheImageSize() {
        let cases: [(width: Int?, height: Int?, variant: TimelineLinkPreview.Variant, line: UInt)] = [
            (1200, 630, .large, #line),
            (300, 300, .large, #line),
            (660, 300, .large, #line),
            (661, 300, .small, #line),
            (299, 200, .small, #line),
            (600, 800, .small, #line),
            (nil, nil, .text, #line),
            (0, 0, .text, #line),
        ]
        for item in cases {
            XCTAssertEqual(TimelineLinkPreview.variant(imageWidth: item.width, imageHeight: item.height), item.variant, line: item.line)
        }
    }

    // No card on a message with a file, even for a link in its caption, nor on an unsent one.
    func testOnlyATextMessageHasAPreviewCandidate() {
        var message = StoredMessage(id: "m", accountID: "me@example.org", chatID: "alex@example.org", senderID: "alex@example.org",
                                    body: "> me\n> old https://quoted.example/x\nsee example.org/a and https://news.example/b")
        XCTAssertEqual(message.linkPreviewCandidate(uploadHosts: [])?.absoluteString, "https://example.org/a")
        XCTAssertEqual(message.linkPreviewCandidate(uploadHosts: ["example.org"])?.absoluteString, "https://news.example/b")

        var withFile = message
        withFile.attachment = StoredAttachment(name: "photo.jpg", mediaType: "image/jpeg", size: 1, hash: "", secret: Data())
        XCTAssertNil(withFile.linkPreviewCandidate(uploadHosts: []))
        message.isRetracted = true
        XCTAssertNil(message.linkPreviewCandidate(uploadHosts: []))
    }

    func testRestoringShowsAFreshCachedPreviewAndFetchesNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LinkPreviewModelTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = try MessageStore(url: folder.appending(path: "messages.sqlite"))
        let now = Date(timeIntervalSince1970: 1_789_380_000), account = "me@example.org"
        for (name, age) in [("kept", 60), ("stale", LinkPreviewCacheEntry.successLifetime)] {
            try await cache.saveLinkPreviewCacheEntry(LinkPreviewCacheEntry(accountID: account, url: "https://\(name).example/", fetchedAt: now - age,
                                                                             status: .ok, title: name))
        }
        let resolver = RecordingResolver()
        let center = LinkPreviewCenter(fetcher: LinkPreviewFetcher(resolver: resolver))
        center.use(account: account, folder: nil, cache: cache)
        for name in ["kept", "stale", "unknown"] {
            await center.restore(try XCTUnwrap(URL(string: "https://\(name).example/")), at: now)?.value
        }
        XCTAssertEqual(center.results.mapValues(\.title), ["https://kept.example/": "kept"])
        let asked = await resolver.hosts
        XCTAssertEqual(asked, [])
    }
}

private actor RecordingResolver: HostResolving {
    private(set) var hosts: [String] = []
    func addresses(of host: String) -> [[UInt8]] { hosts.append(host); return [] }
}

import MessageStore
import XCTest
@testable import HausXMPP

final class MacMediaQuickLookTests: XCTestCase {
    private static func item(_ index: Int) -> ChatLibraryItem {
        ChatLibraryItem(StoredMessage(id: "m\(index)", accountID: "me@example.org", chatID: "alex@example.org", senderID: "alex@example.org", body: "",
                                      sentAt: Date(timeIntervalSince1970: Double(index)),
                                      attachment: StoredAttachment(name: "\(index).jpg", mediaType: "image/jpeg", size: 1, hash: "", secret: Data([1]))))
    }

    private let items = (0..<10).map(MacMediaQuickLookTests.item)

    func testOnlyDownloadedItemsJoinTheCollectionInChatOrder() {
        let downloaded: Set = ["m1", "m4", "m5"]
        let entries = MacQuickLookCollection.entries(items) { downloaded.contains($0.id) ? URL(fileURLWithPath: "/cache/\($0.id)") : nil }
        XCTAssertEqual(entries.map(\.id), ["m1", "m4", "m5"])
        XCTAssertEqual(entries.first?.file, URL(fileURLWithPath: "/cache/m1"))
    }

    func testTheSelectionOffersItsNeighboursToTheDownloadPolicyAndAsksForPagesNearAnEnd() {
        XCTAssertEqual(MacQuickLookCollection.neighbours(of: "m5", in: items).map(\.id), ["m2", "m3", "m4", "m5", "m6", "m7", "m8"])
        XCTAssertEqual(MacQuickLookCollection.neighbours(of: "m1", in: items).map(\.id), ["m0", "m1", "m2", "m3", "m4"])
        XCTAssertEqual(MacQuickLookCollection.neighbours(of: "gone", in: items).map(\.id), [])

        let middle = MacQuickLookCollection.wantedPages(for: "m5", in: items, hasOlder: true, hasNewer: true)
        XCTAssertFalse(middle.older || middle.newer)
        let start = MacQuickLookCollection.wantedPages(for: "m2", in: items, hasOlder: true, hasNewer: true)
        XCTAssertTrue(start.older)
        XCTAssertFalse(start.newer)
        let end = MacQuickLookCollection.wantedPages(for: "m7", in: items, hasOlder: true, hasNewer: true)
        XCTAssertTrue(end.newer)
        let loaded = MacQuickLookCollection.wantedPages(for: "m9", in: items, hasOlder: true, hasNewer: false)
        XCTAssertFalse(loaded.newer, "nothing newer exists")
    }
}

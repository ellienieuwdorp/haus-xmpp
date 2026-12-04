import UniformTypeIdentifiers
import XCTest
@testable import HausXMPP

final class ComposerPasteTests: XCTestCase {
    private let photo = ["public.jpeg", "com.apple.mobileslideshow.asset.localidentifier"]
    private let gif = ["com.compuserve.gif", "com.apple.mobileslideshow.asset.localidentifier"]
    private let textFile = ["com.apple.DocumentManager.FINode.File", "public.plain-text"]

    func testWhatAPasteAttaches() {
        XCTAssertEqual(PasteContents.attached([gif, photo]), [0, 1])
        XCTAssertEqual(PasteContents.attached([textFile, ["public.utf8-plain-text"]]), [0], "a copied text file is a file, not its text")
        XCTAssertNil(PasteContents.attached([["public.utf8-plain-text"]]))
        XCTAssertNil(PasteContents.attached([["public.html", "public.png"]]), "a copied web page pastes its text")
        XCTAssertNil(PasteContents.attached([["public.utf8-plain-text"], photo]))
        XCTAssertNil(PasteContents.attached([["public.url"]]))
        XCTAssertNil(PasteContents.attached([["com.apple.DocumentManager.FINode.File", "public.folder"]]))
    }

    func testAnAnimationIsLoadedRatherThanItsStill() {
        XCTAssertEqual(PasteContents.type(["public.png", "com.compuserve.gif"]), .gif)
    }
}

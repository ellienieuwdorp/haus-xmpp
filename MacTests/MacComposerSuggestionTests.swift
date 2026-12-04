import AppKit
import XCTest
@testable import HausXMPP

// Without a text view: any text in one makes the system's text input window, and the test host has no windows.
@MainActor final class MacComposerSuggestionTests: XCTestCase {
    func testOnlyTheSystemsCompletionIsASuggestion() throws {
        let name = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "NSTextCompletionAttributeName"))
        let completion = NSAttributedString.Key(name.load(as: NSString.self) as String)
        XCTAssertTrue(MacComposerTextView.isSuggestion(NSAttributedString(string: "row", attributes: [completion: true])))
        let composed = NSAttributedString(string: "にほん", attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue])
        XCTAssertFalse(MacComposerTextView.isSuggestion(composed), "an input method's text is kept")
        XCTAssertFalse(MacComposerTextView.isSuggestion("plain"))
    }
}

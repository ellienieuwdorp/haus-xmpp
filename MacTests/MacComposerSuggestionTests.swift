import AppKit
import XCTest
@testable import HausXMPP

// AppKit shows an inline prediction as marked text carrying this attribute, after the caret.
@MainActor final class MacComposerSuggestionTests: XCTestCase {
    private let state = MacComposerState()
    private var textView: MacComposerTextView!
    private var coordinator: MacComposerTextField.Coordinator!
    private var sends = 0

    override func setUp() async throws {
        textView = MacComposerTextView(usingTextLayoutManager: true)
        textView.configure()
        coordinator = MacComposerTextField.Coordinator(state: state)
        textView.delegate = coordinator
        textView.actions = MacComposerKeyActions(send: { [unowned self] in sends += 1 }, editLast: { false }, cancel: { false },
                                                 attach: { _ in false }, canAttach: { false })
        state.textView = textView
    }

    private func type(_ text: String, suggesting completion: String) throws {
        // AppKit's own name for the attribute.
        let name = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "NSTextCompletionAttributeName"))
        let key = name.load(as: NSString.self) as String
        textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.setMarkedText(NSAttributedString(string: completion, attributes: [NSAttributedString.Key(key): true]),
                               selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(textView.string, text + completion, "the suggestion shows")
    }

    func testSendLeavesOutASuggestionNobodyAccepted() throws {
        try type("See you tomor", suggesting: "row")
        state.commitComposition()
        XCTAssertEqual(state.draft, "See you tomor")
    }

    func testReturnSendsWhileASuggestionShows() throws {
        try type("See you tomor", suggesting: "row")
        XCTAssertTrue(textView.handleCommand(#selector(NSResponder.insertNewline(_:)), modifiers: []))
        XCTAssertEqual(sends, 1)
    }
}

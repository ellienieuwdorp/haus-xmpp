import MessagingCore
import SwiftUI
import UIKit
import XCTest
@testable import HausXMPP

@MainActor @Observable private final class FieldUpdates {
    var count = 0
    @ObservationIgnored var shown: XCTestExpectation?
}

// SwiftUI updates every view it hosts in one pass, so this one reports the pass that hands the field its draft. Apart from
// the field, so that asking for a pass gives the field nothing new by itself.
private struct UpdateMarker: View {
    let updates: FieldUpdates
    var body: some View { Marker(updates: updates, count: updates.count) }

    private struct Marker: UIViewRepresentable {
        let updates: FieldUpdates
        let count: Int

        func makeUIView(context: Context) -> UIView { UIView() }

        func updateUIView(_ view: UIView, context: Context) {
            guard count == updates.count else { return }
            updates.shown?.fulfill()
            updates.shown = nil
        }
    }
}

// SwiftUI pushes a cleared draft into the field only in its next update; a keyboard edit landing before then must not
// write the sent text back.
@MainActor
final class ComposerClearTests: XCTestCase {
    private struct Field: View {
        @Bindable var state: ComposerState
        var body: some View {
            TextField("Message", text: $state.draft, axis: .vertical)
                .lineLimit(1...5)
                .background(FieldAnchor { [state] in state.fieldAnchor = $0 })
        }
    }

    private let updates = FieldUpdates()
    private var window: UIWindow!
    private var state: ComposerState!
    private var field: UITextView!

    override func setUp() async throws {
        state = ComposerState()
        // A window outside a scene cannot become key, and the field could not take the keyboard.
        window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIHostingController(rootView: Field(state: state).background(UpdateMarker(updates: updates)))
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        await settle()
        field = try XCTUnwrap(state.fieldAnchor.flatMap(ComposerState.textView(behind:)))
        XCTAssertTrue(field.becomeFirstResponder())
        await settle()
    }

    override func tearDown() async throws {
        field?.resignFirstResponder()
        window.isHidden = true
        window = nil
        state = nil
        field = nil
    }

    // SwiftUI's next update, and the one after it, which shows anything the field wrote back during the first.
    private func settle() async {
        for _ in 0..<2 {
            let shown = expectation(description: "SwiftUI updated")
            updates.shown = shown
            updates.count += 1
            await fulfillment(of: [shown], timeout: 30)
        }
    }

    private func assertEmpty(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(state.draft, "", file: file, line: line)
        XCTAssertEqual(field.text, "", file: file, line: line)
        XCTAssertTrue(field.isFirstResponder, "the keyboard stays up", file: file, line: line)
    }

    func testAKeyboardEditBeforeTheUpdateCannotBringTheTextBack() async {
        field.insertText("see you tomorrow")
        await settle()
        XCTAssertEqual(state.draft, "see you tomorrow")
        state.clearDraft()
        // Any keyboard edit makes SwiftUI read the field's text back into the draft.
        field.delegate?.textViewDidChange?(field)
        await settle()
        assertEmpty()
    }

    func testAWordStillBeingComposedIsNotCommittedBack() async {
        field.insertText("see you ")
        field.setMarkedText("tomor", selectedRange: NSRange(location: 5, length: 0))
        await settle()
        XCTAssertEqual(state.draft, "see you tomor")
        state.clearDraft()
        field.unmarkText()
        await settle()
        assertEmpty()
    }

    // An autocorrection or prediction worked out on the old text and delivered after the clear.
    func testAnEditAimedAtTheOldTextBringsBackOnlyItsOwnWord() async throws {
        field.insertText("see you tomorow")
        await settle()
        let start = try XCTUnwrap(field.position(from: field.beginningOfDocument, offset: 8))
        let word = try XCTUnwrap(field.textRange(from: start, to: field.endOfDocument))
        state.clearDraft()
        field.replace(word, withText: "tomorrow")
        await settle()
        XCTAssertFalse(state.draft.contains("see you"))
        XCTAssertEqual(field.text, state.draft)
    }

    // Emptying the field from code drops its undo history, so a shake or ⌘Z cannot put the sent text back.
    func testUndoCannotBringTheSentTextBack() async throws {
        field.insertText("see you tomorrow")
        await settle()
        let undo = try XCTUnwrap(field.undoManager)
        XCTAssertTrue(undo.canUndo)
        state.clearDraft()
        XCTAssertFalse(undo.canUndo)
        undo.undo()
        await settle()
        assertEmpty()
    }

    func testTypingAfterTheClearStartsAFreshDraft() async {
        field.insertText("first")
        await settle()
        state.clearDraft()
        field.insertText("second")
        await settle()
        XCTAssertEqual(state.draft, "second")
        XCTAssertEqual(field.text, "second")
    }

    func testAFailureStillPutsTheTextBack() async {
        field.insertText("see you tomorrow")
        await settle()
        state.clearDraft()
        await settle()
        state.restoreDraft("see you tomorrow")
        await settle()
        XCTAssertEqual(field.text, "see you tomorrow")
    }

    // `draft` is back where SwiftUI last saw it, so only the field itself can show the text again, and typing on must
    // continue it rather than replace it.
    func testAFailureBeforeTheUpdateStillPutsTheTextBack() async {
        field.insertText("see you tomorrow")
        await settle()
        state.clearDraft()
        state.restoreDraft("see you tomorrow")
        await settle()
        XCTAssertEqual(field.text, "see you tomorrow")
        field.insertText("!")
        await settle()
        XCTAssertEqual(state.draft, "see you tomorrow!")
    }

    func testAFailureLeavesNewTypingAlone() async {
        field.insertText("see you tomorrow")
        await settle()
        state.clearDraft()
        field.insertText("and")
        await settle()
        state.restoreDraft("see you tomorrow")
        await settle()
        XCTAssertEqual(state.draft, "and")
        XCTAssertEqual(field.text, "and")
    }

    // UIKit shows an inline prediction as marked text in these colours, after the caret.
    func testASuggestionNobodyAcceptedStaysOutOfTheDraft() async {
        let draft = ChatDrafts().draft(account: "a", chat: "bob")
        state.open(draft)
        field.insertText("See you tomor")
        field.setAttributedMarkedText(NSAttributedString(string: "row", attributes: [.foregroundColor: UIColor.systemGray, .backgroundColor: UIColor.clear]),
                                      selectedRange: NSRange(location: 0, length: 0))
        await settle()
        XCTAssertEqual(field.text, "See you tomorrow", "the suggestion shows")
        XCTAssertEqual(state.draftForSend(), "See you tomor")
        XCTAssertEqual(draft.text, "See you tomor")
        field.unmarkText()
        await settle()
        XCTAssertEqual(state.draftForSend(), "See you tomorrow", "an accepted suggestion is sent")
        XCTAssertEqual(draft.text, "See you tomorrow")
    }

    func testAnEditIsNotTheDraftAndGivesItBack() async {
        let draft = ChatDrafts().draft(account: "a", chat: "bob")
        state.open(draft)
        field.insertText("half a thought")
        await settle()
        state.loadedEdit = "message"
        state.draft = "an old message"
        await settle()
        XCTAssertEqual(draft.text, "half a thought")
        state.endEdit()
        await settle()
        XCTAssertEqual(field.text, "half a thought")
    }
}

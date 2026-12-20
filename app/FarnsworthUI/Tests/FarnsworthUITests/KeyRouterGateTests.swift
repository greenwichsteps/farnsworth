import XCTest
import AppKit
import WebKit
@testable import FarnsworthUI

@MainActor
final class KeyRouterGateTests: XCTestCase {
    /// Exhaustive over the gate's inputs: the ONLY true cases are Gmail, list or email, no modal, and
    /// no modifier or Shift alone.
    func testOnlyGmailListOrEmailUnmodifiedOrShiftWithNoModalMayConsider() {
        let mods: [NSEvent.ModifierFlags] = [[], .shift, .capsLock, [.shift, .capsLock],
                                             .command, .option, .control, .function, [.shift, .option]]
        for preset in KeyboardPreset.allCases {
            for responder in [ResponderKind.list, .email, .other] {
                for isModal in [false, true] {
                    for m in mods {
                        let expected = preset == .gmail && responder != .other && !isModal
                            && m.subtracting(.capsLock).isSubset(of: .shift)
                        XCTAssertEqual(KeyRouterGate.mayConsider(preset: preset, responder: responder,
                                                                 isModal: isModal, modifiers: m),
                                       expected, "\(preset) \(responder) modal=\(isModal) \(m)")
                    }
                }
            }
        }
    }

    func testTheEmailViewIsAnEmailWhateverThePaneSays() {
        let web = PaneScrollingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        XCTAssertEqual(ResponderKind.classify(web, pane: .sidebar), .email)
        XCTAssertEqual(ResponderKind.classify(web, pane: nil), .email)
    }

    // MARK: Editable content inside an email (final review, finding 1)

    /// A plain body: the email view, loaded for real with the production configuration, is `.email`.
    func testALoadedPlainEmailIsAnEmail() async throws {
        let f = EditableEmailFixture()
        defer { f.close() }
        await f.load("<p>Lunch on Friday?</p>")
        let tag = await f.activeTag()
        XCTAssertEqual(tag, "BODY")
        // Give WebKit the same time the editable cases get to report an editor state, then read.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(f.web.inputContext)
        XCTAssertEqual(ResponderKind.classify(f.web, pane: .list), .email)
    }

    /// A focused `<textarea>` in an email (the sanitizer keeps it; it takes typing with
    /// JavaScript off) makes the email view `.other`, so no Gmail key fires while you type into it.
    func testAFocusedTextareaInAnEmailIsNotAnEmail() async throws {
        let f = EditableEmailFixture()
        defer { f.close() }
        await f.load("<p>Comments:</p><textarea id=t autofocus></textarea>")
        await f.focus(id: "t")   // as a click would; `autofocus` alone raced the load once in ~10 runs
        let tag = await f.activeTag()
        XCTAssertEqual(tag, "TEXTAREA", "focus did not land in the textarea; the test would prove nothing")
        let reported = await f.waitForInputContext(true)
        XCTAssertTrue(reported, "WebKit never reported editable focus")
        XCTAssertEqual(ResponderKind.classify(f.web, pane: .list), .other)
        XCTAssertEqual(ResponderKind.classify(f.web, pane: nil), .other)
    }

    /// A focused contenteditable, the other kind of editable content an email can carry.
    func testAFocusedContentEditableInAnEmailIsNotAnEmail() async throws {
        let f = EditableEmailFixture()
        defer { f.close() }
        await f.load("<p>x</p><div id=t contenteditable=true>edit me</div>")
        await f.focus(id: "t")
        let tag = await f.activeTag()
        XCTAssertEqual(tag, "DIV", "focus did not land in the contenteditable")
        let reported = await f.waitForInputContext(true)
        XCTAssertTrue(reported, "WebKit never reported editable focus")
        XCTAssertEqual(ResponderKind.classify(f.web, pane: .list), .other)
    }

    /// Leaving the textarea gives the keys back: the signal is read at every key, never cached.
    func testBlurringTheTextareaMakesItAnEmailAgain() async throws {
        let f = EditableEmailFixture()
        defer { f.close() }
        await f.load("<p>x</p><textarea id=t autofocus></textarea>")
        await f.focus(id: "t")
        let focused = await f.waitForInputContext(true)
        XCTAssertTrue(focused)
        XCTAssertEqual(ResponderKind.classify(f.web, pane: .list), .other)
        _ = try? await f.web.evaluateJavaScript("document.activeElement.blur(); true", in: nil,
                                                contentWorld: .world(name: EmailWebView.worldName))
        let blurred = await f.waitForInputContext(false)
        XCTAssertTrue(blurred)
        XCTAssertEqual(ResponderKind.classify(f.web, pane: .list), .email)
    }

    /// The list and the sidebar are both `SwiftUIOutlineListView` (probed 2026-10-14), so a table is the
    /// list only when the window's focused pane says so.
    func testATableIsTheListOnlyWhenTheListPaneHasFocus() {
        let table = NSTableView()
        XCTAssertEqual(ResponderKind.classify(table, pane: .list), .list)
        XCTAssertEqual(ResponderKind.classify(table, pane: .sidebar), .other)
        XCTAssertEqual(ResponderKind.classify(table, pane: nil), .other)
    }

    /// A text field (or the field editor behind it) is never a table or an email view, so no pane
    /// mirror, stale or not, can make typing count.
    func testTextInputIsNeverListOrEmail() {
        for responder: NSResponder in [NSTextField(), NSTextView(), NSSearchField()] {
            XCTAssertEqual(ResponderKind.classify(responder, pane: .list), .other)
        }
        XCTAssertEqual(ResponderKind.classify(nil, pane: .list), .other)
    }
}

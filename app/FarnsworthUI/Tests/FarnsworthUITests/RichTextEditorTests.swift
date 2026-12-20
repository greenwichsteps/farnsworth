import XCTest
import AppKit
import SwiftUI
@testable import FarnsworthUI

@MainActor
final class RichTextEditorTests: XCTestCase {
    private func luminance(_ c: NSColor) -> CGFloat {
        let s = c.usingColorSpace(.sRGB) ?? c
        return (s.redComponent + s.greenComponent + s.blueComponent) / 3
    }

    // Dark-mode compose was unreadable (screenshot 2026-08-26): the NSTextView never took its text
    // color from the palette, so text fell back to a dark default on the dark compose surface. The
    // editor's text color must follow the palette so it flips to light in dark mode.
    func testEditorColorsFollowPalette() {
        let tv = NSTextView()

        RichTextEditor.applyEditorColors(tv, palette: .dark)
        guard let darkText = tv.textColor else { return XCTFail("dark: textColor not set") }
        XCTAssertGreaterThan(luminance(darkText), 0.5, "dark-mode editor text must be LIGHT")

        RichTextEditor.applyEditorColors(tv, palette: .light)
        guard let lightText = tv.textColor else { return XCTFail("light: textColor not set") }
        XCTAssertLessThan(luminance(lightText), 0.5, "light-mode editor text must be DARK")
    }

    // The caret and typing color must follow too, so a freshly-typed character is visible.
    func testEditorInsertionAndTypingColorFollowPalette() {
        let tv = NSTextView()
        RichTextEditor.applyEditorColors(tv, palette: .dark)
        guard let caret = tv.insertionPointColor else { return XCTFail("no insertion point color") }
        XCTAssertGreaterThan(luminance(caret), 0.5, "dark-mode caret must be light")
        let typing = tv.typingAttributes[.foregroundColor] as? NSColor
        XCTAssertNotNil(typing, "typing attributes must carry a foreground color")
        XCTAssertGreaterThan(luminance(typing!), 0.5, "dark-mode typed text must be light")
    }

    // MARK: - GRE-482: a reply types ABOVE the quoted original

    /// Founder report, 2026-09-18: hitting Reply put the cursor under the quoted text, so a reply was
    /// written below the message being replied to. `focus()` only made the text view first responder
    /// and never touched the insertion point, which NSTextView leaves at the end of the string.
    ///
    /// `ComposeModel.quote` builds the body as "\n\n" + the "On ... wrote:" header + the quoted lines,
    /// so position 0 is the blank line the reply is meant to go on.
    func testTheCaretLandsAboveTheQuotedOriginal() {
        let tv = NSTextView()
        let body = ComposeModel.quote(sender: "Ada <ada@x.com>",
                                      date: Date(timeIntervalSince1970: 0),
                                      plain: "the original message")
        tv.textStorage?.setAttributedString(body)
        tv.setSelectedRange(NSRange(location: tv.string.count, length: 0))   // where NSTextView leaves it

        RichTextEditor.placeCaretAtStart(tv)

        let caret = tv.selectedRange().location
        XCTAssertEqual(caret, 0)
        let beforeCaret = String(tv.string.prefix(caret))
        XCTAssertFalse(beforeCaret.contains(">"),
                       "nothing quoted may sit above the caret, or the reply is written below the original")
    }

    /// The caret must be an insertion point, not a selection: landing with the whole body selected would
    /// make the first keystroke delete the quoted original.
    func testTheCaretIsAnInsertionPointNotASelection() {
        let tv = NSTextView()
        tv.textStorage?.setAttributedString(NSAttributedString(string: "\n\n> quoted"))
        tv.setSelectedRange(NSRange(location: 0, length: tv.string.count))

        RichTextEditor.placeCaretAtStart(tv)

        XCTAssertEqual(tv.selectedRange().length, 0)
    }

    // MARK: - The caret survives a model change that leaves the text alone (founder, 2026-09-30)

    /// Founder report, 2026-09-30: Reply opened with the cursor at the BOTTOM, under the quote, though
    /// GRE-482 puts it at the top. The editor colours its text for dark mode, which changes the
    /// storage's attributes, so the "has the model's text changed?" check compared the model's text
    /// with the editor's own coloured copy, always saw a difference, and reloaded the text on EVERY
    /// update, which moves NSTextView's insertion point to the end. Recipient autocomplete made a
    /// model change land just after every compose opened (its address book), which is what exposed it.
    @Observable @MainActor final class Holder {
        var text: NSAttributedString
        var tick = 0
        init(_ text: NSAttributedString) { self.text = text }
    }

    private struct Host: View {
        @Bindable var holder: Holder
        var body: some View {
            VStack {
                Text("\(holder.tick)")
                RichTextEditor(text: $holder.text)
            }
            .frame(width: 400, height: 300)
            .environment(\.palette, .dark)
        }
    }

    private func textView(in view: NSView) -> NSTextView? {
        if let tv = view as? NSTextView { return tv }
        for sub in view.subviews { if let tv = textView(in: sub) { return tv } }
        return nil
    }

    private func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }

    func testAModelChangeThatLeavesTheTextAloneKeepsTheCaret() throws {
        let holder = Holder(ComposeModel.quote(sender: "Ada <ada@x.com>", date: Date(timeIntervalSince1970: 0),
                                               plain: "the original\nsecond line"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Host(holder: holder))
        pump()
        let tv = try XCTUnwrap(textView(in: window.contentView!))
        RichTextEditor.placeCaretAtStart(tv)

        holder.tick += 1   // e.g. the address book landing: the model changes, its text does not
        pump()

        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: 0),
                       "an update that did not change the text moved the caret")
    }

    /// The other half: a change the MODEL makes to the text (prefill, Discard's revert) must still
    /// reach the editor.
    func testAModelChangeToTheTextStillReachesTheEditor() throws {
        let holder = Holder(NSAttributedString(string: "before"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Host(holder: holder))
        pump()
        let tv = try XCTUnwrap(textView(in: window.contentView!))

        holder.text = NSAttributedString(string: "after")
        pump()

        XCTAssertEqual(tv.string, "after")
    }

    /// An empty body must not crash or produce an out-of-range selection.
    func testAnEmptyBodyIsSafe() {
        let tv = NSTextView()
        RichTextEditor.placeCaretAtStart(tv)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: 0))
    }
}

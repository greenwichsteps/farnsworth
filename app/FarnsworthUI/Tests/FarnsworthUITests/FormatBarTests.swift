import XCTest
import AppKit
import SwiftUI
@testable import FarnsworthUI

/// GRE-548: the rest of the formatting bar, from the editor's action to the HTML that is sent.
@MainActor
final class FormatBarTests: XCTestCase {
    private func textView(_ text: String, select range: NSRange) -> NSTextView {
        let tv = NSTextView(usingTextLayoutManager: false)
        tv.isRichText = true
        tv.isEditable = true
        tv.textStorage?.setAttributedString(NSAttributedString(string: text,
                                                               attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        tv.setSelectedRange(range)
        return tv
    }
    private func html(_ tv: NSTextView) -> String { RichTextHTML.html(from: tv.textStorage!) }

    func testStrikethroughIsSentAsS() {
        let tv = textView("one two", select: NSRange(location: 4, length: 3))
        tv.toggleStrikethrough()
        XCTAssertEqual(html(tv), "<div>one <s>two</s></div>")
        tv.toggleStrikethrough()
        XCTAssertEqual(html(tv), "<div>one two</div>", "a second press takes it off")
    }

    func testTextColourAndHighlightAreOneSpan() {
        let tv = textView("hey", select: NSRange(location: 0, length: 3))
        tv.setTextColor(.red)
        tv.setHighlight(.yellow)
        XCTAssertEqual(html(tv), "<div><span style=\"color:#cc0000;background-color:#ffff00\">hey</span></div>")
        tv.setTextColor(nil)
        tv.setHighlight(nil)
        XCTAssertEqual(html(tv), "<div>hey</div>")
    }

    func testAFontKeepsBoldAndIsSentAsItsStack() throws {
        let tv = textView("hey", select: NSRange(location: 0, length: 3))
        tv.textStorage!.addAttribute(.font, value: NSFontManager.shared.convert(.systemFont(ofSize: 13), toHaveTrait: .boldFontMask),
                                     range: NSRange(location: 0, length: 3))
        tv.setFontFamily(.georgia)
        let font = try XCTUnwrap(tv.textStorage!.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(font.familyName, "Georgia")
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.bold), "bold survives a font change")
        XCTAssertEqual(html(tv), "<div><b><span style=\"font-family:Georgia,serif\">hey</span></b></div>")
        tv.setFontFamily(.sansSerif)
        XCTAssertEqual(html(tv), "<div><b>hey</b></div>", "the default font sends no style")
    }

    /// Code stays code whatever font is chosen around it.
    func testAFontLeavesCodeAlone() {
        let tv = textView("x", select: NSRange(location: 0, length: 1))
        tv.textStorage!.addAttribute(.font, value: CodeStyle.font(), range: NSRange(location: 0, length: 1))
        tv.setFontFamily(.georgia)
        XCTAssertEqual(html(tv), "<div><code>x</code></div>")
    }

    func testIndentIsSentAsAMarginAndStopsAtBothEnds() {
        let tv = textView("a\nb", select: NSRange(location: 0, length: 0))
        tv.indent(by: 1); tv.indent(by: 1)
        XCTAssertEqual(html(tv), "<div style=\"margin-left:80px\">a</div><div>b</div>", "only the caret's paragraph")
        for _ in 0..<10 { tv.indent(by: 1) }
        XCTAssertTrue(html(tv).contains("margin-left:\(40 * ParagraphIndent.maxLevel)px"))
        for _ in 0..<10 { tv.indent(by: -1) }
        XCTAssertEqual(html(tv), "<div>a</div><div>b</div>")
    }

    /// Indent and alignment share the paragraph's one style attribute, and neither undoes the other.
    func testIndentKeepsTheAlignment() {
        let tv = textView("a", select: NSRange(location: 0, length: 0))
        let controller = RichTextEditingController()
        controller.textView = tv
        controller.setAlignment(.center)
        tv.indent(by: 1)
        XCTAssertEqual(html(tv), "<div style=\"text-align:center;margin-left:40px\">a</div>")
    }

    func testClearFormattingKeepsTheLink() {
        let tv = textView("hey", select: NSRange(location: 0, length: 3))
        tv.textStorage!.addAttribute(.link, value: URL(string: "https://x.com")!, range: NSRange(location: 0, length: 3))
        tv.toggleStrikethrough(); tv.setTextColor(.blue); tv.setHighlight(.green); tv.setFontFamily(.verdana)
        tv.clearFormatting()
        XCTAssertEqual(html(tv), "<div><a href=\"https://x.com\">hey</a></div>")
    }

    /// The light/dark switch repaints every character in the palette's colour; a chosen colour is
    /// painted back on top, so the editor still shows what will be sent.
    func testADarkModeRepaintKeepsAChosenColour() throws {
        let tv = textView("hey", select: NSRange(location: 0, length: 3))
        tv.setTextColor(.red)
        RichTextEditor.applyEditorColors(tv, palette: .dark)
        let shown = try XCTUnwrap(tv.textStorage!.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        XCTAssertEqual(shown, TextColor.red.color)
    }

    /// No choice made in the editor means no style sent: a pasted run's own colour or font is not one.
    func testAPastedColourIsNotSent() {
        let tv = textView("hey", select: NSRange(location: 0, length: 0))
        tv.textStorage!.addAttributes([.foregroundColor: NSColor.green, .backgroundColor: NSColor.red,
                                       .font: NSFont(name: "Georgia", size: 13)!], range: NSRange(location: 0, length: 3))
        XCTAssertEqual(html(tv), "<div>hey</div>")
    }

    /// Founder, 2026-11-03: selecting a photo grew the compose window past its own edges, because the
    /// bar's controls are fixed-size and its MINIMUM width is what the window honours. However many it
    /// shows, the bar must fit any width it is given.
    func testTheBarNeverWidensTheWindowEvenWithAPhotoSelected() throws {
        let controller = RichTextEditingController()
        controller.photoSelection.photo = try XCTUnwrap(InlinePhoto(data: TestImages.data(100, 50), filename: "a.png"))
        let host = NSHostingController(rootView: RichTextFormatToolbar(controller: controller).environment(\.palette, .light))
        XCTAssertLessThanOrEqual(host.sizeThatFits(in: CGSize(width: 300, height: 100)).width, 300)
    }
}

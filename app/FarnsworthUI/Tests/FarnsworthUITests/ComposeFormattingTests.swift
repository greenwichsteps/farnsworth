import XCTest
import AppKit
@testable import FarnsworthUI

/// Alignment, text size and code in the compose editor (GRE-201).
///
/// The risk is not the editing; it is the SERIALIZER. This HTML is sent, and these three are the
/// first features to put a `style=` attribute in it. Everything emitted comes from a closed set, so
/// the tests below are mostly about proving nothing else can get in.
final class ComposeFormattingValueTests: XCTestCase {
    func testSizeIsReadBackFromAFontAsTheNearestOfTheFour() {
        XCTAssertEqual(TextSize.of(.systemFont(ofSize: 13)), .normal)
        XCTAssertEqual(TextSize.of(.systemFont(ofSize: 11)), .small)
        XCTAssertEqual(TextSize.of(.systemFont(ofSize: 20)), .huge)
        // Nearest, not exact. A pasted 14pt run is described as something rather than silently
        // treated as normal and re-emitted at 13.
        XCTAssertEqual(TextSize.of(.systemFont(ofSize: 15)), .large)
        XCTAssertEqual(TextSize.of(nil), .normal)
    }

    /// Left emits nothing. Otherwise every `<div>` in every message would carry a style attribute
    /// saying what a paragraph already is.
    func testLeftAlignmentCostsNoAttribute() {
        XCTAssertNil(TextAlignment.left.css)
        XCTAssertEqual(TextAlignment.center.css, "center")
        XCTAssertEqual(TextAlignment.justify.css, "justify")
    }

    /// `.natural` is what an untouched paragraph carries, and it is left in every language this
    /// ships in. Reading it as anything else would align every message ever written.
    func testAnUntouchedParagraphReadsAsLeft() {
        XCTAssertEqual(TextAlignment.of(nil), .left)
        XCTAssertEqual(TextAlignment.of(NSParagraphStyle.default), .left)
    }

    /// Asked of the FONT, not of its name: the editor's own monospaced font, a pasted Menlo and a
    /// pasted Courier are all code, and the name Apple returns is not a thing to depend on.
    func testCodeIsFixedPitchRatherThanAFontName() {
        XCTAssertTrue(CodeStyle.isCode(CodeStyle.font()))
        XCTAssertTrue(CodeStyle.isCode(NSFont(name: "Menlo", size: 13)))
        XCTAssertFalse(CodeStyle.isCode(.systemFont(ofSize: 13)))
        XCTAssertFalse(CodeStyle.isCode(nil))
    }
}

/// What actually reaches the wire.
final class ComposeFormattingHTMLTests: XCTestCase {
    private func html(_ build: (NSMutableAttributedString) -> Void) -> String {
        let s = NSMutableAttributedString(string: "hello")
        build(s)
        return RichTextHTML.html(from: s)
    }

    func testAnUnformattedParagraphIsUnchanged() {
        XCTAssertEqual(html { _ in }, "<div>hello</div>")
    }

    func testAlignmentGoesOnTheBlockAndNotOnTheRuns() {
        let out = html { s in
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            s.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: s.length))
        }
        XCTAssertEqual(out, "<div style=\"text-align:center\">hello</div>")
    }

    func testSizeIsEmittedOnlyWhenItIsNotTheBodySize() {
        let normal = html { s in
            s.addAttribute(.font, value: NSFont.systemFont(ofSize: 13), range: NSRange(location: 0, length: s.length))
        }
        XCTAssertEqual(normal, "<div>hello</div>", "every run carried a redundant style attribute")

        let large = html { s in
            s.addAttribute(.font, value: NSFont.systemFont(ofSize: 16), range: NSRange(location: 0, length: s.length))
        }
        XCTAssertEqual(large, "<div><span style=\"font-size:16px\">hello</span></div>")
    }

    func testCodeBecomesACodeElement() {
        let out = html { s in
            s.addAttribute(.font, value: CodeStyle.font(), range: NSRange(location: 0, length: s.length))
        }
        XCTAssertEqual(out, "<div><code>hello</code></div>")
    }

    /// Bold and italic wrap AROUND code and size, not inside them, so the tags nest rather than
    /// interleave. Interleaved tags are what a strict parser rejects.
    func testBoldCodeNestsRatherThanInterleaves() {
        let out = html { s in
            let bold = NSFontManager.shared.convert(CodeStyle.font(ofSize: 16), toHaveTrait: .boldFontMask)
            s.addAttribute(.font, value: bold, range: NSRange(location: 0, length: s.length))
        }
        XCTAssertEqual(out, "<div><b><span style=\"font-size:16px\"><code>hello</code></span></b></div>")
    }

    /// A list item takes the alignment too, or centring a bulleted line does nothing.
    func testAListItemCarriesItsAlignment() {
        let s = NSMutableAttributedString(string: "item")
        s.addAttribute(.fwListKind, value: "ul", range: NSRange(location: 0, length: s.length))
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        s.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: s.length))
        XCTAssertEqual(RichTextHTML.html(from: s), "<ul><li style=\"text-align:right\">item</li></ul>")
    }

    /// The whole reason these values are a closed set. Nothing a user can type reaches a `style=`
    /// attribute, so there is no quoting question to get wrong — a quote in the TEXT stays a quote,
    /// which is correct in a text node and is what `escapeText` has always done.
    func testTextIsStillEscapedAroundTheNewTags() {
        let s = NSMutableAttributedString(string: "a <b> & \"q\"")
        s.addAttribute(.font, value: CodeStyle.font(ofSize: 20), range: NSRange(location: 0, length: s.length))
        XCTAssertEqual(RichTextHTML.html(from: s),
                       "<div><span style=\"font-size:20px\"><code>a &lt;b&gt; &amp; \"q\"</code></span></div>")
    }

    /// And the values that DO reach an attribute can only be the ones written in the enums: an
    /// alignment is one of four words and a size is one of four integers, neither built from text.
    func testNothingArbitraryCanReachAStyleAttribute() {
        for alignment in TextAlignment.allCases {
            XCTAssertTrue(alignment.css.map { ["center", "right", "justify"].contains($0) } ?? true,
                          "\(alignment) emits \(alignment.css ?? "nothing")")
        }
        for size in TextSize.allCases {
            XCTAssertEqual(size.points, size.points.rounded(), "\(size) would emit a fractional px value")
        }
    }
}

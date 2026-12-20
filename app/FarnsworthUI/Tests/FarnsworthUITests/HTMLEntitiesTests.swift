import XCTest
@testable import FarnsworthUI

/// Gmail's `snippet` is HTML-escaped, so a row showed `Let&#39;s keep tomorrow` (GRE-447 live-verify).
final class HTMLEntitiesTests: XCTestCase {
    func testDecodesEachNamedEntity() {
        XCTAssertEqual(HTMLEntities.decode("a &amp; b"), "a & b")
        XCTAssertEqual(HTMLEntities.decode("&lt;tag&gt;"), "<tag>")
        XCTAssertEqual(HTMLEntities.decode("&quot;quoted&quot;"), "\"quoted\"")
        XCTAssertEqual(HTMLEntities.decode("it&apos;s"), "it's")
        XCTAssertEqual(HTMLEntities.decode("a&nbsp;b"), "a\u{00A0}b", "nbsp decodes to U+00A0, not a plain space")
    }

    func testDecodesDecimalReferences() {
        XCTAssertEqual(HTMLEntities.decode("Let&#39;s keep tomorrow"), "Let's keep tomorrow")
        XCTAssertEqual(HTMLEntities.decode("&#128512;"), "\u{1F600}", "any valid scalar, not only ASCII")
    }

    func testDecodesHexReferencesInEitherCase() {
        XCTAssertEqual(HTMLEntities.decode("Let&#x27;s"), "Let's")
        XCTAssertEqual(HTMLEntities.decode("Let&#X27;s"), "Let's")
        XCTAssertEqual(HTMLEntities.decode("&#x1f600;"), "\u{1F600}")
    }

    func testIsASinglePassSoAnEscapedReferenceStaysLiteral() {
        XCTAssertEqual(HTMLEntities.decode("&amp;#39;"), "&#39;", "decoding must not run again over its own output")
        XCTAssertEqual(HTMLEntities.decode("&amp;amp;"), "&amp;")
    }

    /// Mail bodies use far more than a snippet's six (live check, 2026-11-04: a quoted receipt read
    /// "Open the Order Management Center &rarr;"). The whole HTML 4 set is decoded.
    func testDecodesTheNamedEntitiesMailUses() {
        XCTAssertEqual(HTMLEntities.decode("Center &rarr; &larr;"), "Center \u{2192} \u{2190}")
        XCTAssertEqual(HTMLEntities.decode("a&mdash;b&ndash;c&hellip;"), "a\u{2014}b\u{2013}c\u{2026}")
        XCTAssertEqual(HTMLEntities.decode("&copy; &reg; &trade; &euro;5"), "\u{00A9} \u{00AE} \u{2122} \u{20AC}5")
        XCTAssertEqual(HTMLEntities.decode("caf&eacute; &Eacute;"), "caf\u{00E9} \u{00C9}")
        XCTAssertEqual(HTMLEntities.decode("&lsquo;x&rsquo; &ldquo;y&rdquo; &bull;"), "\u{2018}x\u{2019} \u{201C}y\u{201D} \u{2022}")
    }

    func testAQuoteDecodesThem() {
        XCTAssertTrue(PlainText.quotable(html: "<p>Open the Order Management Center &rarr;</p>").contains("Center \u{2192}"))
    }

    func testLeavesAnUnknownNamedEntityAsWritten() {
        XCTAssertEqual(HTMLEntities.decode("&foo; bar"), "&foo; bar")
        XCTAssertEqual(HTMLEntities.decode("&AMP;"), "&AMP;", "named entities are case-sensitive")
    }

    func testLeavesABareAmpersandAsWritten() {
        XCTAssertEqual(HTMLEntities.decode("Tom & Jerry"), "Tom & Jerry")
        XCTAssertEqual(HTMLEntities.decode("trailing &"), "trailing &")
        XCTAssertEqual(HTMLEntities.decode("&&amp;"), "&&", "a bare & does not swallow the reference after it")
    }

    func testLeavesAnInvalidOrUnterminatedReferenceAsWritten() {
        XCTAssertEqual(HTMLEntities.decode("&#1114112;"), "&#1114112;", "one past U+10FFFF is not a scalar")
        XCTAssertEqual(HTMLEntities.decode("&#xD800;"), "&#xD800;", "a surrogate is not a scalar")
        XCTAssertEqual(HTMLEntities.decode("&#99999999999999999999;"), "&#99999999999999999999;", "no overflow trap")
        XCTAssertEqual(HTMLEntities.decode("Let&#39s"), "Let&#39s", "unterminated")
        XCTAssertEqual(HTMLEntities.decode("&amp"), "&amp", "unterminated at the end of the string")
        XCTAssertEqual(HTMLEntities.decode("&#; &#x; &#xG1;"), "&#; &#x; &#xG1;", "no digits, or a non-hex digit")
    }

    func testAStringWithNoAmpersandIsReturnedUnchanged() {
        let s = "Plain snippet; nothing #39 to decode"
        XCTAssertEqual(HTMLEntities.decode(s), s)
    }
}

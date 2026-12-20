import XCTest
@testable import FarnsworthUI

/// GRE-199: the signature and the quoted original are carried verbatim and joined at send, because
/// the editor's serialiser would strip them.
final class ComposeAssemblyTests: XCTestCase {
    private let typed = OutgoingBody(html: "<div>Thanks</div>", text: "Thanks")

    /// A signature as Gmail stores it: a table of font tags around a
    /// remote logo. Nothing in `RichTextHTML`'s allowlist can express any of it.
    private let realSignature = """
        <div dir="ltr"><table cellpadding="0"><tbody><tr><td>\
        <font color="#003b77" face="Calibri, Arial"><b>Lee Wang</b></font></td></tr><tr><td>\
        <span style="color:rgb(0,59,119)">Greenwich Steps<br><br>\
        <img width="96" height="48" src="https://ci3.googleusercontent.com/mail-sig/EXAMPLE"></span>\
        </td></tr></tbody></table></div>
        """

    // MARK: order

    func testNothingIsAddedWhenThereIsNeitherASignatureNorAQuote() {
        XCTAssertEqual(ComposeAssembly.assemble(typed: typed, signatureHTML: nil, quoted: nil), typed)
    }

    /// Founder decision, 2026-09-23. A signature BELOW the quote reads as though it belongs to the
    /// person being quoted.
    func testTheSignatureSitsAboveTheQuote() {
        let quoted = OutgoingBody(html: "<div>&gt; hello</div>", text: "> hello")
        let out = ComposeAssembly.assemble(typed: typed, signatureHTML: "<i>Lee</i>", quoted: quoted)

        let sig = try! XCTUnwrap(out.html.range(of: "<i>Lee</i>"))
        let quote = try! XCTUnwrap(out.html.range(of: "&gt; hello"))
        XCTAssertLessThan(sig.lowerBound, quote.lowerBound)
        XCTAssertTrue(out.html.hasPrefix("<div>Thanks</div>"), out.html)
    }

    func testTheSignatureSurvivesExactly() {
        let out = ComposeAssembly.assemble(typed: typed, signatureHTML: realSignature, quoted: nil)
        XCTAssertTrue(out.html.contains(realSignature),
                      "the signature was rewritten on its way out")
        XCTAssertTrue(out.html.contains("ci3.googleusercontent.com"), "the logo was dropped")
        XCTAssertTrue(out.html.contains("<table"), "the layout was dropped")
    }

    /// A signature the user switched off, or an account that has none, adds nothing at all — not even
    /// the spacer, which would otherwise leave a stray blank line above the quote.
    func testAnAbsentOrEmptySignatureAddsNothing() {
        for sig in [nil, "", "   \n  "] as [String?] {
            XCTAssertEqual(ComposeAssembly.assemble(typed: typed, signatureHTML: sig, quoted: nil), typed,
                           "signature \(String(describing: sig)) was not treated as absent")
        }
    }

    // MARK: the plain alternative

    /// The whole reason `OutgoingBody` is a pair. `MIMEBuilder` emits `multipart/alternative` whenever
    /// it has both, so a signature spliced into the HTML and forgotten in the text would reach a
    /// plain-text reader as a message that simply is not signed.
    func testTheSignatureReachesThePlainAlternativeToo() {
        let out = ComposeAssembly.assemble(typed: typed, signatureHTML: realSignature, quoted: nil)
        XCTAssertTrue(out.text.contains("Lee Wang"), out.text)
        XCTAssertTrue(out.text.contains("Greenwich Steps"), out.text)
        XCTAssertFalse(out.text.contains("<"), "markup leaked into the plain part: \(out.text)")
        XCTAssertFalse(out.text.contains("googleusercontent"), "an image URL is not readable text")
    }

    func testTheQuotedOriginalKeepsItsOwnPlainForm() {
        let quoted = OutgoingBody(html: "<div>&gt; hello</div>", text: "> hello")
        let out = ComposeAssembly.assemble(typed: typed, signatureHTML: nil, quoted: quoted)
        XCTAssertEqual(out.text, "Thanks\n\n> hello")
    }
}

final class PlainTextFromHTMLTests: XCTestCase {
    /// A break is a line; an inline tag is not. `<b>Lee</b> Wang` must stay one line, or every bolded
    /// word in a signature becomes its own paragraph.
    func testInlineTagsDoNotBreakTheLine() {
        XCTAssertEqual(PlainText.from(html: "<b>Lee</b> <i>Wang</i>"), "Lee Wang")
    }

    func testBlockTagsAndBreaksDo() {
        XCTAssertEqual(PlainText.from(html: "Lee Wang<br>Greenwich Steps"), "Lee Wang\nGreenwich Steps")
        XCTAssertEqual(PlainText.from(html: "<div>a</div><div>b</div>"), "a\nb")
    }

    func testAttributesDoNotLeakIntoTheText() {
        XCTAssertEqual(PlainText.from(html: #"<td colspan="2" style="color:red">Lee</td>"#), "Lee")
        XCTAssertEqual(PlainText.from(html: #"<img src="https://x/y.png">"#), "")
    }

    /// Entities are decoded AFTER the tags are stripped. The other order would let a signature that
    /// talks about `&lt;div&gt;` have that read as a real tag and thrown away.
    func testEntitiesAreDecodedAndNotMistakenForTags() {
        XCTAssertEqual(PlainText.from(html: "Ben &amp; Jerry"), "Ben & Jerry")
        XCTAssertEqual(PlainText.from(html: "use &lt;div&gt; here"), "use <div> here")
    }

    func testRunsOfBlankLinesAreCollapsedAndTheEdgesTrimmed() {
        XCTAssertEqual(PlainText.from(html: "<div><br><br><br>Lee<br></div>"), "Lee")
    }
}

import XCTest
@testable import FarnsworthUI

/// GRE-188 §6.1: `cid:` references become `data:` URIs before the HTML reaches the sandbox.
final class InlineImageHTMLTests: XCTestCase {
    private let png = InlineImageBytes(mimeType: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47]))
    private let pngURI = "data:image/png;base64,iVBORw=="
    /// The inlined URI, carrying the mark and the id the HTML named (GRE-553).
    private func uri(_ id: String) -> String { pngURI + "#" + InlineImageHTML.fragment(contentID: id, mark: mark) }
    private let mark = InlineImageHTML.mark(accountId: "acct", messageId: "m1")

    func testRewritesDoubleQuotedSingleQuotedAndUnquotedSrc() {
        let images = ["logo": png]
        XCTAssertEqual(InlineImageHTML.rewrite(html: "<img src=\"cid:logo\">", images: images, mark: mark),
                       "<img src=\"\(uri("logo"))\">")
        XCTAssertEqual(InlineImageHTML.rewrite(html: "<img src='cid:logo'>", images: images, mark: mark),
                       "<img src=\"\(uri("logo"))\">")
        XCTAssertEqual(InlineImageHTML.rewrite(html: "<img src=cid:logo alt=x>", images: images, mark: mark),
                       "<img src=\"\(uri("logo"))\" alt=x>")
    }

    func testIsCaseInsensitiveOnSrcAndCID() {
        XCTAssertEqual(InlineImageHTML.rewrite(html: "<IMG SRC = \"CID:logo\">", images: ["logo": png], mark: mark),
                       "<IMG SRC = \"\(uri("logo"))\">")
    }

    /// Fails if the id is looked up as written: `ii%5F1a07` names the part `ii_1a07`.
    func testPercentDecodesTheIDBeforeLookup() {
        XCTAssertEqual(InlineImageHTML.rewrite(html: "<img src=\"cid:ii%5F1a07\">", images: ["ii_1a07": png], mark: mark),
                       "<img src=\"\(uri("ii_1a07"))\">")
    }

    /// An unmatched `cid:` is normal in a quoted reply (spec §3) and must stay as it is, rendering blank.
    func testAnUnknownIDIsLeftUntouched() {
        let html = "<img src=\"cid:quoted-logo\"><img src=\"cid:logo\">"
        XCTAssertEqual(InlineImageHTML.rewrite(html: html, images: ["logo": png], mark: mark),
                       "<img src=\"cid:quoted-logo\"><img src=\"\(uri("logo"))\">")
    }

    /// Fails if SVG is inlined: it is a document format even inside `<img>` (§6.1).
    func testOnlyRasterTypesAreInlined() {
        let svg = InlineImageBytes(mimeType: "image/svg+xml", data: Data("<svg/>".utf8))
        XCTAssertEqual(InlineImageHTML.rewrite(html: "<img src=\"cid:logo\">", images: ["logo": svg], mark: mark),
                       "<img src=\"cid:logo\">")
        for type in ["image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp", "image/tiff"] {
            let out = InlineImageHTML.rewrite(html: "<img src=\"cid:x\">",
                                              images: ["x": InlineImageBytes(mimeType: type, data: Data([1]))], mark: mark)
            XCTAssertTrue(out.contains("src=\"data:\(type);base64,"), "\(type) was not inlined: \(out)")
        }
    }

    func testOnlyTheSrcAttributeItselfIsRewritten() {
        XCTAssertEqual(InlineImageHTML.rewrite(html: "<img data-src=\"cid:logo\" src=\"cid:logo\">",
                                               images: ["logo": png], mark: mark),
                       "<img data-src=\"cid:logo\" src=\"\(uri("logo"))\">")
    }

    /// GRE-188: BodyFetcher decides "referenced" case-insensitively, so the rewrite's lookup must agree,
    /// or a saved image whose HTML `cid:` differs in case from its stored Content-ID renders blank.
    func testLookupIsCaseInsensitiveOnTheStoredID() {
        XCTAssertEqual(InlineImageHTML.rewrite(html: "<img src=\"cid:LOGO\">", images: ["logo": png], mark: mark),
                       "<img src=\"\(uri("LOGO"))\">")
    }

    /// GRE-188: two stored ids differing only by case must not let the lowercased fallback map shadow
    /// an EXACT match. The map alone would pick "LOGO" (sorts first), but the HTML asks for "logo" exactly.
    func testExactCaseMatchWinsOverTheLowercasedFallback() {
        let other = InlineImageBytes(mimeType: "image/png", data: Data([0xAA]))
        XCTAssertEqual(InlineImageHTML.rewrite(html: "<img src=\"cid:logo\">",
                                               images: ["LOGO": other, "logo": png], mark: mark),
                       "<img src=\"\(uri("logo"))\">")
    }

    /// GRE-188 final review F3. One stored image plus any number of references to it was unbounded output:
    /// every match emits the whole base64 payload, and an `<img src="cid:a">` costs about 20 bytes to
    /// write. Measured on the unbudgeted rewrite, 3.4 KB of HTML and a 5 MB image produced a 1,333 MB
    /// string at 2.5 GB peak RSS, and the string is then retained, copied by the sanitizer and handed to
    /// WebKit. Past the budget a reference is left exactly as written, which is already what an unknown id
    /// does: it renders blank.
    func testTheRewriteStopsInliningOnceItHasEmittedItsBudget() {
        let budget = 25 * 1_024 * 1_024
        let image = InlineImageBytes(mimeType: "image/png", data: Data(repeating: 0x41, count: 1_000_000))
        let references = 40
        let html = String(repeating: "<img src=\"cid:a\">", count: references)

        let out = InlineImageHTML.rewrite(html: html, images: ["a": image], mark: mark)

        XCTAssertLessThanOrEqual(out.utf8.count, budget + html.utf8.count, "the output is bounded")
        let inlined = out.components(separatedBy: "data:image/png;base64,").count - 1
        XCTAssertGreaterThan(inlined, 0, "the references that fit are still inlined")
        XCTAssertLessThan(inlined, references, "the rest stay as written")
        XCTAssertTrue(out.hasPrefix("<img src=\"data:image/png;base64,"), "the early ones are the inlined ones")
        XCTAssertTrue(out.hasSuffix("<img src=\"cid:a\">"), "the late ones render blank")
    }

    /// Real mailers send `image/jpg` and `image/pjpeg` for JPEG images (GRE-188); both must inline,
    /// canonicalized to the correct IANA type `image/jpeg`, or they would otherwise render blank.
    func testJPEGVariantsInlineAsImageJPEG() {
        for type in ["image/jpg", "image/pjpeg"] {
            let out = InlineImageHTML.rewrite(html: "<img src=\"cid:x\">",
                                              images: ["x": InlineImageBytes(mimeType: type, data: Data([1]))], mark: mark)
            XCTAssertTrue(out.contains("src=\"data:image/jpeg;base64,"), "\(type) was not canonicalized: \(out)")
        }
    }
}

extension InlineImageHTMLTests {
    /// GRE-553: the fragment is the message's mark and the HTML's id, percent-encoded so no `#`, quote
    /// or space can end it early.
    func testTheFragmentCarriesTheMarkAndAnEncodedID() {
        XCTAssertEqual(InlineImageHTML.fragment(contentID: "a b\"#c", mark: "fwx"), "fwx.a%20b%22%23c")
    }

    /// One mark per message, the same each time (so a re-render reloads nothing), never another
    /// message's: a mark that leaves the app cannot be forged into a different email.
    func testTheMarkIsTheMessagesOwn() {
        let a = InlineImageHTML.mark(accountId: "acct", messageId: "m1")
        XCTAssertEqual(a, InlineImageHTML.mark(accountId: "acct", messageId: "m1"))
        XCTAssertNotEqual(a, InlineImageHTML.mark(accountId: "acct", messageId: "m2"))
        XCTAssertNotEqual(a, InlineImageHTML.mark(accountId: "other", messageId: "m1"))
        XCTAssertNotEqual(InlineImageHTML.mark(accountId: "a\u{1}b", messageId: "c"), InlineImageHTML.mark(accountId: "a", messageId: "b\u{1}c"),
                          "the account's length is part of what is signed, so no split of the two runs together")
        XCTAssertEqual(a.count, 26)
        XCTAssertTrue(a.hasPrefix("fw"))
    }
}

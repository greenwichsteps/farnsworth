import XCTest
import Foundation
import GmailAPI
@testable import GmailSync

/// Shared by the GmailSyncTests target (no `import Compose` in tests, per the ComposerTests pattern).
func b64url(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

final class ReceivedMIMETests: XCTestCase {
    private func textPart(_ mime: String, _ text: String, charset: String = "utf-8") -> GmailMessagePart {
        let data = (charset.lowercased().hasPrefix("iso") ? text.data(using: .isoLatin1)! : Data(text.utf8))
        return GmailMessagePart(mimeType: mime,
            headers: [.init(name: "Content-Type", value: "\(mime); charset=\(charset)")],
            body: .init(data: b64url(data)))
    }

    func testTextPlainOnly() {
        let p = ReceivedMIME.parse(textPart("text/plain", "Hello there"))
        XCTAssertEqual(p.plain, "Hello there")
        XCTAssertNil(p.html)
        XCTAssertTrue(p.attachments.isEmpty)
    }

    func testMultipartAlternative() {
        let root = GmailMessagePart(mimeType: "multipart/alternative",
            parts: [textPart("text/plain", "plain body"), textPart("text/html", "<b>rich</b>")])
        let p = ReceivedMIME.parse(root)
        XCTAssertEqual(p.plain, "plain body")
        XCTAssertEqual(p.html, "<b>rich</b>")
    }

    func testNonUTF8Charset() {
        let p = ReceivedMIME.parse(textPart("text/plain", "café", charset: "iso-8859-1"))
        XCTAssertEqual(p.plain, "café")
    }

    private func attachmentPart(_ mime: String, filename: String, attachmentId: String?, size: Int) -> GmailMessagePart {
        GmailMessagePart(partId: "9", mimeType: mime, filename: filename,
            headers: [.init(name: "Content-Disposition", value: "attachment; filename=\"\(filename)\"")],
            body: .init(attachmentId: attachmentId, size: size, data: attachmentId == nil ? "SGk" : nil))
    }

    func testMixedBodyPlusAttachment() {
        let root = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            textPart("text/plain", "see attached"),
            attachmentPart("application/pdf", filename: "f.pdf", attachmentId: "att1", size: 123),
        ])
        let p = ReceivedMIME.parse(root)
        XCTAssertEqual(p.plain, "see attached")
        XCTAssertEqual(p.attachments, [ParsedAttachment(attachmentId: "att1", filename: "f.pdf", mimeType: "application/pdf", size: 123)])
    }

    func testNestedRelatedInlineImage() {
        let root = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            GmailMessagePart(mimeType: "multipart/alternative", parts: [
                textPart("text/plain", "hi"),
                GmailMessagePart(mimeType: "multipart/related", parts: [
                    textPart("text/html", "<img src=cid:x>"),
                    attachmentPart("image/png", filename: "x.png", attachmentId: "att2", size: 9),
                ]),
            ]),
        ])
        let p = ReceivedMIME.parse(root)
        XCTAssertEqual(p.plain, "hi")
        XCTAssertEqual(p.html, "<img src=cid:x>")
        XCTAssertEqual(p.attachments.map(\.attachmentId), ["att2"])
    }

    func testInlineAttachmentNoIdSynthesizesFromPartId() {
        let root = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            textPart("text/plain", "body"),
            attachmentPart("text/calendar", filename: "invite.ics", attachmentId: nil, size: 3),
        ])
        let p = ReceivedMIME.parse(root)
        XCTAssertEqual(p.attachments.map(\.attachmentId), ["inline-9"])
    }

    func testCharsetAbsentDefaultsToUTF8() {
        // No Content-Type header at all -> charset defaults to utf-8.
        let part = GmailMessagePart(mimeType: "text/plain", body: .init(data: b64url(Data("plain utf8 ✓".utf8))))
        XCTAssertEqual(ReceivedMIME.parse(part).plain, "plain utf8 ✓")
    }

    func testQuotedCharsetIsStripped() {
        let part = GmailMessagePart(mimeType: "text/plain",
            headers: [.init(name: "Content-Type", value: "text/plain; charset=\"UTF-8\"")],
            body: .init(data: b64url(Data("quoted charset".utf8))))
        XCTAssertEqual(ReceivedMIME.parse(part).plain, "quoted charset")
    }

    /// GRE-540: two plain parts in sequence inside `multipart/mixed` are two pieces of one body, not two
    /// representations of it. Before GRE-540 the first won and the second was dropped.
    func testSequentialTextPlainPartsAreAllKeptInOrder() {
        let root = GmailMessagePart(mimeType: "multipart/mixed",
            parts: [textPart("text/plain", "first"), textPart("text/plain", "second")])
        let p = ReceivedMIME.parse(root)
        XCTAssertEqual(p.plain, "first\nsecond")
        XCTAssertNil(p.html, "no part was HTML, so there is no HTML document to build")
    }

    // MARK: several inline body parts (GRE-540)

    /// mixed > [alternative(plain, html), attachment, html]: an attachment between two text parts. Gmail
    /// shows both bodies in order; we showed only the first. The attachment stays a download chip.
    func testMixedShowsEveryHTMLPartInOrderAndTheAttachmentStaysAnAttachment() {
        let root = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            GmailMessagePart(mimeType: "multipart/alternative", parts: [
                textPart("text/plain", "part one"), textPart("text/html", "<p>part one</p>"),
            ]),
            attachmentPart("application/pdf", filename: "f.pdf", attachmentId: "att1", size: 123),
            textPart("text/html", "<p>part two</p>"),
        ])
        let p = ReceivedMIME.parse(root)
        let html = try? XCTUnwrap(p.html)
        let one = html?.range(of: "<p>part one</p>"), two = html?.range(of: "<p>part two</p>")
        XCTAssertNotNil(one); XCTAssertNotNil(two)
        if let one, let two { XCTAssertLessThan(one.lowerBound, two.lowerBound, "parts keep their order") }
        XCTAssertEqual(html?.components(separatedBy: "part one").count, 2,
                       "the alternative's plain sibling must not ALSO be appended")
        XCTAssertEqual(p.plain, "part one", "plain holds the plain representations only")
        XCTAssertEqual(p.attachments, [ParsedAttachment(attachmentId: "att1", filename: "f.pdf",
                                                        mimeType: "application/pdf", size: 123)])
    }

    /// An alternative is ONE body in two forms: the HTML is chosen, exactly once and byte-identical, and the
    /// plain sibling is neither converted nor appended to it.
    func testAlternativeYieldsItsHTMLExactlyOnce() {
        let root = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            GmailMessagePart(mimeType: "multipart/alternative", parts: [
                textPart("text/plain", "same words"), textPart("text/html", "<b>same words</b>"),
            ]),
        ])
        let p = ReceivedMIME.parse(root)
        XCTAssertEqual(p.html, "<b>same words</b>")
        XCTAssertEqual(p.plain, "same words")
    }

    /// mixed > [html, plain-only]: the combined HTML needs the plain part as HTML, escaped (it is text,
    /// not markup: a `<script>` in it is words on the page) with its line breaks kept.
    func testAPlainOnlyPartAfterAnHTMLPartIsEscapedIntoTheHTML() {
        let root = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            textPart("text/html", "<p>main</p>"),
            textPart("text/plain", "footer <script>x</script> & co\nline two"),
        ])
        let p = ReceivedMIME.parse(root)
        let html = p.html ?? ""
        XCTAssertTrue(html.hasPrefix("<p>main</p>"), html)
        XCTAssertTrue(html.contains("footer &lt;script&gt;x&lt;/script&gt; &amp; co<br>line two"), html)
        XCTAssertFalse(html.contains("<script>"), "plain text must never become markup")
        XCTAssertEqual(p.plain, "footer <script>x</script> & co\nline two")
    }

    /// A single part is returned exactly as decoded: no wrapper, no separator.
    func testASinglePartMessageIsUnchanged() {
        XCTAssertEqual(ReceivedMIME.parse(textPart("text/html", "<p>only</p>")).html, "<p>only</p>")
        let plain = ReceivedMIME.parse(textPart("text/plain", "only\n"))
        XCTAssertEqual(plain.plain, "only\n")
        XCTAssertNil(plain.html)
    }

    // MARK: inline images (GRE-188 §5.1)

    private func imagePart(_ mime: String, contentID: String?, filename: String? = nil,
                           attachmentId: String? = nil, data: Data? = nil, size: Int? = nil) -> GmailMessagePart {
        var headers: [GmailMessageMeta.Header] = [.init(name: "Content-Type", value: mime)]
        if let contentID { headers.append(.init(name: "Content-ID", value: contentID)) }
        return GmailMessagePart(partId: "3", mimeType: mime, filename: filename, headers: headers,
                                body: .init(attachmentId: attachmentId, size: size, data: data.map(b64url)))
    }

    /// Gmail serves even a small named inline part by `attachmentId` (measured, spec §3). Fails if the
    /// attachment branch returns before the inline check, or if the image stops being a download chip.
    func testANamedInlineImageIsFoundByContentIDAndStaysAnAttachment() {
        let root = GmailMessagePart(mimeType: "multipart/related", parts: [
            textPart("text/html", "<img src=\"cid:ii_1a07\">"),
            imagePart("image/png", contentID: "<ii_1a07>", filename: "logo.png", attachmentId: "att9", size: 14000),
        ])
        let p = ReceivedMIME.parse(root)
        XCTAssertEqual(p.inlineImages, [ParsedInlineImage(contentId: "ii_1a07", mimeType: "image/png", size: 14000,
                                                          source: .attachment(id: "att9"))])
        XCTAssertEqual(p.attachments.map(\.attachmentId), ["att9"])
    }

    /// The inline `body.data` form, which ReceivedMIME dropped before GRE-188 as an unnamed non-text part.
    func testAnUnnamedInlineImageWithBodyDataCarriesItsBytes() {
        let bytes = Data([0x47, 0x49, 0x46, 0x38])
        let root = GmailMessagePart(mimeType: "multipart/related", parts: [
            textPart("text/html", "<img src=\"cid:dot\">"),
            imagePart("image/gif", contentID: "<dot>", data: bytes, size: 4),
        ])
        let p = ReceivedMIME.parse(root)
        XCTAssertEqual(p.inlineImages, [ParsedInlineImage(contentId: "dot", mimeType: "image/gif", size: 4,
                                                          source: .data(bytes))])
        XCTAssertTrue(p.attachments.isEmpty, "an unnamed inline image is not a download chip")
    }

    func testContentIDWhitespaceAndOneBracketPairAreStripped() {
        XCTAssertEqual(ReceivedMIME.contentID(fromHeader: "  <3b43170bdec0678c_0.1>\r\n"), "3b43170bdec0678c_0.1")
        XCTAssertEqual(ReceivedMIME.contentID(fromHeader: "bare-id"), "bare-id")
        XCTAssertEqual(ReceivedMIME.contentID(fromHeader: "<<nested>>"), "<nested>", "one pair only")
    }

    /// Fails if the `image/` test is dropped: a calendar invite or a PDF with a Content-ID is not an image.
    func testANonImagePartWithAContentIDIsNotAnInlineImage() {
        let root = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            textPart("text/html", "<p>invite</p>"),
            imagePart("text/calendar", contentID: "<cal1>", data: Data("BEGIN:VCALENDAR".utf8)),
            imagePart("application/pdf", contentID: "<pdf1>", filename: "f.pdf", attachmentId: "att1"),
        ])
        XCTAssertTrue(ReceivedMIME.parse(root).inlineImages.isEmpty)
    }

    func testAnImageWithoutAContentIDIsOnlyAnAttachment() {
        let root = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            textPart("text/plain", "photo attached"),
            imagePart("image/jpeg", contentID: nil, filename: "photo.jpg", attachmentId: "att2"),
        ])
        let p = ReceivedMIME.parse(root)
        XCTAssertTrue(p.inlineImages.isEmpty)
        XCTAssertEqual(p.attachments.map(\.attachmentId), ["att2"])
    }

    // MARK: GRE-382 invitations

    private func calText(_ id: String, _ mime: String, _ text: String) -> GmailMessagePart {
        GmailMessagePart(partId: id, mimeType: mime, body: .init(data: b64url(Data(text.utf8))))
    }

    func testAnInlineCalendarPartInAlternativeIsKeptAndIsNotBody() throws {
        let ics = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nEND:VCALENDAR\r\n"
        let root = GmailMessagePart(partId: "", mimeType: "multipart/alternative", parts: [
            calText("0", "text/plain", "plain words"),
            calText("1", "text/html", "<p>html</p>"),
            calText("2", "text/calendar; method=REQUEST", ics),
        ])
        let parsed = ReceivedMIME.parse(root)
        XCTAssertEqual(parsed.calendar, .text(ics))
        XCTAssertEqual(parsed.plain, "plain words")
        XCTAssertFalse(parsed.html?.contains("VCALENDAR") ?? false)
        XCTAssertTrue(parsed.attachments.isEmpty, "an inline part is not an attachment")
    }

    func testAnICSAttachmentIsKeptByIdAndStillListed() {
        let root = GmailMessagePart(partId: "", mimeType: "multipart/mixed", parts: [
            calText("0", "text/plain", "see attached"),
            GmailMessagePart(partId: "1", mimeType: "application/ics", filename: "invite.ics",
                             body: .init(attachmentId: "ATT1", size: 900, data: nil)),
        ])
        let parsed = ReceivedMIME.parse(root)
        XCTAssertEqual(parsed.calendar, .attachment(id: "ATT1"))
        XCTAssertEqual(parsed.attachments.map(\.attachmentId), ["ATT1"])
    }

    func testTheFirstCalendarPartWinsAndAnOctetStreamICSIsFoundByName() {
        let root = GmailMessagePart(partId: "", mimeType: "multipart/mixed", parts: [
            GmailMessagePart(partId: "1", mimeType: "application/octet-stream", filename: "Invite.ICS",
                             body: .init(attachmentId: "FIRST", size: 9, data: nil)),
            calText("2", "text/calendar", "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n"),
        ])
        XCTAssertEqual(ReceivedMIME.parse(root).calendar, .attachment(id: "FIRST"))
    }

    func testAMessageWithoutACalendarPartHasNone() {
        XCTAssertNil(ReceivedMIME.parse(calText("0", "text/plain", "hi")).calendar)
    }
}

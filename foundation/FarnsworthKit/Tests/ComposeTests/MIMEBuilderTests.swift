import XCTest
@testable import Compose

/// Deterministic, distinct boundaries so nested multiparts don't collide.
final class Boundaries: @unchecked Sendable {
    private var n = 0
    func next() -> String { n += 1; return "BOUNDARY\(n)" }
}

final class MIMEBuilderTests: XCTestCase {
    private func builder() -> MIMEBuilder {
        let b = Boundaries()
        return MIMEBuilder(boundaryProvider: { b.next() })
    }
    private func string(_ d: Data) -> String { String(decoding: d, as: UTF8.self) }

    /// Decode the base64 body that follows a part's blank line, up to the next boundary/CRLF run.
    private func decodedBody(after marker: String, in mime: String) -> String? {
        guard let r = mime.range(of: marker) else { return nil }
        let rest = mime[r.upperBound...]
        guard let blank = rest.range(of: "\r\n\r\n") else { return nil }
        let afterBlank = rest[blank.upperBound...]
        let b64 = afterBlank.prefix(while: { $0 != "-" })   // stop at the next "--boundary"
            .replacingOccurrences(of: "\r\n", with: "")
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func testTextOnly() {
        let mime = string(builder().build(OutgoingMessage(to: ["a@b.com"], subject: "Hello", text: "Hi there")))
        XCTAssertTrue(mime.contains("To: a@b.com"))
        XCTAssertTrue(mime.contains("Subject: Hello"))
        XCTAssertTrue(mime.contains("MIME-Version: 1.0"))
        XCTAssertTrue(mime.contains("Content-Type: text/plain; charset=utf-8"))
        XCTAssertTrue(mime.contains("\r\n"))
        XCTAssertEqual(decodedBody(after: "text/plain; charset=utf-8", in: mime), "Hi there")
    }

    func testTextPlusHtmlIsAlternative() {
        let mime = string(builder().build(OutgoingMessage(to: ["a@b.com"], subject: "S", text: "plain", html: "<b>rich</b>")))
        XCTAssertTrue(mime.contains("Content-Type: multipart/alternative; boundary=\"BOUNDARY1\""))
        XCTAssertTrue(mime.contains("Content-Type: text/plain; charset=utf-8"))
        XCTAssertTrue(mime.contains("Content-Type: text/html; charset=utf-8"))
        XCTAssertEqual(decodedBody(after: "text/plain; charset=utf-8", in: mime), "plain")
        XCTAssertEqual(decodedBody(after: "text/html; charset=utf-8", in: mime), "<b>rich</b>")
    }

    /// A pure-ASCII subject/recipient with an embedded CRLF must not be able to splice an
    /// extra header (e.g. a forged Bcc) into the message. Note: the sanitizer strips CR/LF
    /// but does not otherwise alter surviving ASCII text, so the attacker's literal text
    /// ("Bcc: attacker@evil.com") can still appear *merged into* the legitimate header's
    /// value — that's harmless inert content, not a new header. What must never happen is
    /// a *new header line*, which would show up as "\r\nBcc:" (a fresh line starting with
    /// the forged header name).
    func testHeaderValuesRejectCRLFInjection() {
        let mime = string(builder().build(OutgoingMessage(
            to: ["a@b.com\r\nBcc: injected@evil.com"],
            subject: "Hi\r\nBcc: attacker@evil.com",
            text: "body")))

        // No new header line was spliced in.
        XCTAssertFalse(mime.contains("\r\nBcc:"))

        // The CR/LF is gone from the emitted Subject and To values; the injected text
        // survives only as inert content folded onto the legitimate header line.
        XCTAssertTrue(mime.contains("Subject: HiBcc: attacker@evil.com\r\n"))
        XCTAssertTrue(mime.contains("To: a@b.comBcc: injected@evil.com\r\n"))
    }

    /// Base64 body wrapping must CRLF-terminate wrapped lines and never exceed 76 columns;
    /// this is otherwise unexercised by the short bodies in the other tests. This message
    /// has no attachments/html, so the text entity's body runs to the end of the MIME data
    /// (no trailing "--boundary--" to search for) — take the rest of the string as-is.
    func testLongBodyWrapsBase64At76Columns() {
        let longBody = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 6)
        XCTAssertGreaterThan(longBody.count, 200)

        let mime = string(builder().build(OutgoingMessage(to: ["a@b.com"], subject: "Long", text: longBody)))
        XCTAssertEqual(decodedBody(after: "text/plain; charset=utf-8", in: mime), longBody)

        guard let marker = mime.range(of: "text/plain; charset=utf-8"),
              let blank = mime[marker.upperBound...].range(of: "\r\n\r\n") else {
            return XCTFail("could not locate text/plain body")
        }
        let encodedBlock = String(mime[blank.upperBound...])

        // Every "\n" must be part of a "\r\n" pair (no bare LF survives), and splitting on
        // the pair yields only full-width (<=76) wrapped lines plus a shorter remainder.
        XCTAssertEqual(encodedBlock.filter { $0 == "\n" }.count, encodedBlock.filter { $0 == "\r" }.count)
        let lines = encodedBlock.components(separatedBy: "\r\n")
        XCTAssertGreaterThan(lines.count, 1, "body should be long enough to wrap onto multiple lines")
        for line in lines {
            XCTAssertFalse(line.contains("\n") || line.contains("\r"), "line must not contain a bare CR or LF")
            XCTAssertLessThanOrEqual(line.count, 76)
        }
    }

    /// Attachment `filename` and `mimeType` are attacker-controllable strings (e.g. from a
    /// dragged-in file or a forwarded message) and must be sanitized the same way other
    /// header-bound values are: a CRLF in `mimeType` must not splice a new header line, and
    /// an embedded quote in `filename` must not let content escape the `name=`/`filename=`
    /// quoted-string parameter.
    func testAttachmentSanitization() {
        let hostileFilename = "a\".pdf\"; evil=\"x"
        let hostileMimeType = "application/pdf\r\nBcc: evil@x.com"
        let hostile = OutgoingAttachment(filename: hostileFilename, mimeType: hostileMimeType, data: Data("x".utf8))
        let mime = string(builder().build(OutgoingMessage(
            to: ["a@b.com"], subject: "S", text: "body", attachments: [hostile])))

        // No new header line was spliced in via the CRLF embedded in mimeType.
        XCTAssertFalse(mime.contains("\r\nBcc:"))

        // The embedded quote in the hostile filename was stripped, so the malicious
        // "evil=" fragment stays merged *inside* the name=/filename= quoted-string rather
        // than escaping to become its own Content-Type/Content-Disposition parameter.
        XCTAssertTrue(mime.contains("name=\"a.pdf; evil=x\""))
        XCTAssertTrue(mime.contains("filename=\"a.pdf; evil=x\""))

        // A benign filename containing a space (legitimate, common) must survive intact.
        let benign = OutgoingAttachment(filename: "my report.pdf", mimeType: "application/pdf", data: Data("x".utf8))
        let mime2 = string(builder().build(OutgoingMessage(
            to: ["a@b.com"], subject: "S", text: "body", attachments: [benign])))
        XCTAssertTrue(mime2.contains("name=\"my report.pdf\""))
        XCTAssertTrue(mime2.contains("filename=\"my report.pdf\""))
    }

    func testAttachmentsWrapInMixedAndRoundTrip() {
        let bytes = Data([0x00, 0x01, 0x02, 0xFF, 0xFE])
        let mime = string(builder().build(OutgoingMessage(
            to: ["a@b.com"], subject: "S", text: "body",
            attachments: [OutgoingAttachment(filename: "f.bin", mimeType: "application/octet-stream", data: bytes)])))
        XCTAssertTrue(mime.contains("Content-Type: multipart/mixed; boundary=\"BOUNDARY1\""))
        XCTAssertTrue(mime.contains("Content-Disposition: attachment; filename=\"f.bin\""))
        // The attachment body base64 must round-trip to the original bytes.
        let after = mime.range(of: "application/octet-stream")!.upperBound
        let b64 = mime[after...].range(of: "\r\n\r\n").map { String(mime[$0.upperBound...]) }!
            .prefix(while: { $0 != "-" }).replacingOccurrences(of: "\r\n", with: "")
        XCTAssertEqual(Data(base64Encoded: b64), bytes)
    }

    func testNonASCIISubjectIsEncodedWord() {
        let mime = string(builder().build(OutgoingMessage(to: ["a@b.com"], subject: "Café ☕", text: "x")))
        // "Café ☕" utf-8 base64 = "Q2Fmw6kg4piV"
        XCTAssertTrue(mime.contains("Subject: =?UTF-8?B?Q2Fmw6kg4piV?="))
    }

    func testReplyHeaders() {
        let mime = string(builder().build(OutgoingMessage(
            to: ["a@b.com"], subject: "Re: Q", text: "answer",
            inReplyTo: "<parent@mail.gmail.com>",
            references: ["<root@mail.gmail.com>", "<parent@mail.gmail.com>"])))
        XCTAssertTrue(mime.contains("In-Reply-To: <parent@mail.gmail.com>"))
        XCTAssertTrue(mime.contains("References: <root@mail.gmail.com> <parent@mail.gmail.com>"))
    }

    // MARK: GRE-546 photos inside the text

    private let photo = OutgoingAttachment(filename: "car.jpg", mimeType: "image/jpeg", data: Data([0xFF, 0xD8, 1]),
                                           contentID: "img1@farnsworth")
    private let pdf = OutgoingAttachment(filename: "plan.pdf", mimeType: "application/pdf", data: Data([7]))

    /// A photo in the text goes in `multipart/related` beside the HTML that shows it, the shape Gmail,
    /// Apple Mail and Outlook all send, with its `Content-ID` so `cid:` finds it.
    func testAPhotoInTheTextIsRelatedToTheBody() {
        let mime = string(builder().build(OutgoingMessage(to: ["a@b.com"], subject: "S", text: "t",
                                                          html: #"<img src="cid:img1@farnsworth">"#,
                                                          attachments: [photo])))
        XCTAssertTrue(mime.contains("Content-Type: multipart/related; boundary=\"BOUNDARY2\""), mime)
        XCTAssertFalse(mime.contains("multipart/mixed"), "no ordinary attachment, so nothing mixed")
        XCTAssertTrue(mime.contains("Content-ID: <img1@farnsworth>"))
        XCTAssertTrue(mime.contains("Content-Disposition: inline; filename=\"car.jpg\""))
        // The alternative comes first in the related part, then the photo.
        let related = mime.range(of: "multipart/related")!.lowerBound
        let alternative = mime.range(of: "multipart/alternative")!.lowerBound
        let image = mime.range(of: "Content-ID:")!.lowerBound
        XCTAssertLessThan(related, alternative)
        XCTAssertLessThan(alternative, image)
    }

    /// Photos and files together: mixed[ related[ body, photo ], file ].
    func testPhotosAndFilesNestRelatedInsideMixed() {
        let mime = string(builder().build(OutgoingMessage(to: ["a@b.com"], subject: "S", html: "<div>x</div>",
                                                          attachments: [pdf, photo])))
        let mixed = mime.range(of: "multipart/mixed")!.lowerBound
        let related = mime.range(of: "multipart/related")!.lowerBound
        let file = mime.range(of: "Content-Disposition: attachment")!.lowerBound
        let inline = mime.range(of: "Content-Disposition: inline")!.lowerBound
        XCTAssertLessThan(mixed, related)
        XCTAssertLessThan(inline, file, "the photo sits in the related part, before the file")
        XCTAssertEqual(mime.components(separatedBy: "Content-ID:").count - 1, 1, "only the photo has a Content-ID")
    }

    /// A `Content-ID` is a header value, so it cannot carry a line break into the headers.
    func testAContentIDCannotInjectHeaders() {
        let evil = OutgoingAttachment(filename: "a.png", mimeType: "image/png", data: Data([1]),
                                      contentID: "x\r\nBcc: victim@x.com")
        let mime = string(builder().build(OutgoingMessage(to: ["a@b.com"], subject: "S", html: "h", attachments: [evil])))
        XCTAssertFalse(mime.contains("\r\nBcc: victim"), mime)
    }
}

/// The From header, which is what lets a message be sent from an alias (GRE-199).
final class OutgoingFromTests: XCTestCase {
    private func headers(_ msg: OutgoingMessage) -> String {
        let raw = String(decoding: MIMEBuilder(boundaryProvider: { "B" }).build(msg), as: UTF8.self)
        return String(raw.components(separatedBy: "\r\n\r\n").first ?? "")
    }

    /// The default, and the behaviour of every send before aliases existed: no From at all, so Gmail
    /// fills in the account's own. A From emitted for the primary would be a change nobody asked for.
    func testNoFromMeansNoHeader() {
        let h = headers(OutgoingMessage(to: ["a@b.com"], subject: "Hi", text: "x"))
        XCTAssertFalse(h.contains("From:"))
    }

    func testAFromIsEmittedFirst() {
        let h = headers(OutgoingMessage(to: ["a@b.com"], subject: "Hi", text: "x", from: "alias@b.com"))
        XCTAssertTrue(h.hasPrefix("From: alias@b.com\r\nTo: a@b.com"), h)
    }

    /// Encoded as an address list, so a non-ASCII display name is RFC 2047 encoded exactly as a
    /// recipient's is, rather than written as raw bytes into a header.
    func testANonASCIIDisplayNameIsEncoded() {
        let h = headers(OutgoingMessage(to: ["a@b.com"], subject: "Hi", text: "x",
                                        from: "Renée <r@b.com>"))
        XCTAssertTrue(h.contains("From: =?UTF-8?"), h)
        XCTAssertFalse(h.contains("Renée"), "a raw non-ASCII byte in a header")
    }

    /// Where quoting lives, which is NOT here. `encodeAddress` passes an ASCII display name through
    /// verbatim, so `Wang, Lee <lee@b.com>` would parse as two senders. Callers hand it an already
    /// canonical address (`AddressParser.format`, which quotes names with specials), the same way
    /// recipients reach this builder through `LiveOutbox`. This test pins the boundary so that the
    /// next person to look for the quoting finds out where it is instead of adding a second copy.
    func testQuotingIsTheCallersJobNotTheBuilders() {
        let raw = headers(OutgoingMessage(to: ["a@b.com"], subject: "Hi", text: "x",
                                          from: "Wang, Lee <lee@b.com>"))
        XCTAssertTrue(raw.contains("From: Wang, Lee <lee@b.com>"), raw)

        let quoted = headers(OutgoingMessage(to: ["a@b.com"], subject: "Hi", text: "x",
                                             from: "\"Wang, Lee\" <lee@b.com>"))
        XCTAssertTrue(quoted.contains("From: \"Wang, Lee\" <lee@b.com>"), quoted)
    }

    /// An empty string is not an address. Emitting `From:` with nothing after it would be a malformed
    /// header, and Gmail rejects the whole message.
    func testAnEmptyFromIsTreatedAsAbsent() {
        let h = headers(OutgoingMessage(to: ["a@b.com"], subject: "Hi", text: "x", from: ""))
        XCTAssertFalse(h.contains("From:"))
    }

}

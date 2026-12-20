import XCTest
import MailStore
@testable import FarnsworthUI

/// GRE-550: a reply or forward of an email with photos inside its text quotes them in place.
@MainActor
final class QuotePhotosTests: XCTestCase {
    typealias FakeComposing = ComposeModelTests.FakeComposing
    typealias FakeAttachmentFetch = ComposeModelTests.FakeAttachmentFetch

    override func setUp() { PhotoOriginals.directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    static let html = #"<div>Look at this</div><div><img src="cid:p1"></div><div>Nice, right?</div>"#
    let photoBytes = TestImages.data(64, 48, type: .jpeg)

    /// Received `m1` with a photo in its text, saved on disk unless `photoOnDisk` is false, and listed
    /// as an attachment too (`att-p`, as Gmail lists a named inline part), beside a real PDF.
    private func store(photoOnDisk: Bool = true) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>", toRecipients: "me@self.com",
                                            subject: "Photo", internalDate: Date(timeIntervalSince1970: 1), hasAttachments: true)])
        try await s.setBody(MessageBody(messageId: "m1", html: Self.html, plain: "Look at this\n\nNice, right?"), messageID: "m1")
        if photoOnDisk {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
            try photoBytes.write(to: file)
            try await s.upsertInlineImage(InlineImage(messageId: "m1", contentId: "p1", mimeType: "image/jpeg", filePath: file.path))
        }
        try await s.upsertAttachment(Attachment(id: "att-p", messageId: "m1", filename: "IMG.jpeg", mimeType: "image/jpeg"))
        try await s.upsertAttachment(Attachment(id: "att-pdf", messageId: "m1", filename: "plan.pdf", mimeType: "application/pdf"))
        return s
    }
    private func fetch() -> FakeAttachmentFetch {
        let f = FakeAttachmentFetch()
        f.bytesByID = ["att-p": photoBytes, "att-pdf": Data([7])]
        return f
    }

    func testAReplyQuotesThePhotoInPlace() async throws {
        let composing = FakeComposing()
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: composing,
                                   attachmentFetch: fetch())
        XCTAssertTrue(m.body.string.contains("> Look at this\n> \u{FFFC}\n> Nice, right?"), m.body.string.debugDescription)
        XCTAssertEqual(RichTextHTML.inlineImages(in: m.body).map(\.data), [photoBytes])
        XCTAssertTrue(m.attachments.isEmpty, "a reply carries no files by default")
        let html = RichTextHTML.html(from: m.body)
        XCTAssertTrue(html.contains("<blockquote"), html)
        XCTAssertTrue(html.contains("src=\"cid:p1\""), "the photo is in the quote: \(html)")
        let typed = NSMutableAttributedString(string: "Love it")
        typed.append(m.body)
        m.body = typed                                          // an edit, so the save writes
        _ = await m.saveDraftNow()
        XCTAssertEqual(composing.lastSavedAttachments?.compactMap(\.contentID), ["p1"], "sent inline beside the HTML")
        m.autosaveTask?.cancel()
    }

    /// A forward carries the PDF below it, and the photo once, in the quote, not again as a file.
    func testAForwardDoesNotAttachThePhotoItQuotes() async throws {
        let m = await ComposeModel(intent: .forward(parentID: "m1"), store: try await store(), composing: FakeComposing(),
                                   attachmentFetch: fetch())
        XCTAssertEqual(m.attachments.map(\.filename), ["plan.pdf"])
        XCTAssertEqual(RichTextHTML.inlineImages(in: m.body).count, 1)
    }

    /// The same on a reply's Include Original Attachments.
    func testIncludeOriginalAttachmentsSkipsTheQuotedPhoto() async throws {
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: FakeComposing(),
                                   attachmentFetch: fetch())
        await m.includeOriginalAttachments()
        XCTAssertEqual(m.attachments.map(\.filename), ["plan.pdf"])
        m.autosaveTask?.cancel()
    }

    /// A photo that cannot be had leaves the quote as words, as before: a reply never fails over it.
    func testAPhotoThatCannotBeHadQuotesTheWords() async throws {
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(photoOnDisk: false),
                                   composing: FakeComposing(), attachmentFetch: fetch())
        XCTAssertTrue(m.body.string.contains("> Look at this"))
        XCTAssertFalse(m.body.containsAttachments)
        XCTAssertFalse(m.isReadOnlyDraft)
    }

    /// A selection is quoted as selected, words only.
    func testASelectionIsQuotedAsWords() async throws {
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: FakeComposing(),
                                   attachmentFetch: fetch(), quotedSelection: "Nice, right?")
        XCTAssertTrue(m.body.string.contains("> Nice, right?"))
        XCTAssertFalse(m.body.containsAttachments)
    }
}

/// Security review, 2026-11-03 (M1 class): only photos the reading pane SHOWS are quoted and re-sent.
final class RichTextImportVisibilityTests: XCTestCase {
    private func ids(_ html: String) -> [String] { RichTextImport.contentIDs(in: html) }

    func testOnlyTheSrcAttributeCounts() {
        XCTAssertEqual(ids(#"<img data-src="cid:a"><img x-src='cid:b'><img src="cid:c">"#), ["c"])
        XCTAssertEqual(ids(#"<img alt="x" SRC=cid:d>"#), ["d"], "any case, unquoted")
        XCTAssertEqual(ids(#"<img src="cid:e" src="cid:f">"#), ["e"], "the first src, as a browser takes")
    }

    func testAPhotoHiddenOnItsTagIsNotQuoted() {
        for hidden in [#"<img src="cid:a" style="display:none">"#, #"<img src="cid:a" style="visibility: hidden">"#,
                       #"<img src="cid:a" style="opacity:0">"#, #"<img src="cid:a" width="0">"#,
                       #"<img src="cid:a" height="0px">"#, #"<img src="cid:a" hidden>"#,
                       #"<img src="cid:a" style="width:0px;height:10px">"#] {
            XCTAssertEqual(ids(hidden), [], hidden)
        }
        XCTAssertEqual(ids(#"<img src="cid:a" width="320" style="opacity:1">"#), ["a"], "a visible one still counts")
        XCTAssertEqual(ids(#"<img src="cid:a" width="320" style="opacity:0.9">"#), [], "any other opacity fails closed")
    }

    /// Second review: a photo in a comment never renders, and a style can be spelled many ways.
    func testAPhotoInACommentIsNotQuoted() {
        XCTAssertEqual(ids(#"<!-- <img src="cid:a"> --><img src="cid:b">"#), ["b"])
        XCTAssertEqual(ids(#"<img src="cid:b"><!-- unterminated <img src="cid:a">"#), ["b"])
        XCTAssertEqual(PlainText.quotable(html: "<div>seen</div><!-- a > unseen -->"), "seen", "and its words are not quoted")
    }

    func testEverySpellingOfHiddenIsHidden() {
        for style in ["display:\tnone", "DISPLAY: NONE !important", "display:/**/none", "visibility:collapse",
                      "opacity:.01", "width:1px", "max-height:0", "transform:scale(0)", "clip-path:inset(50%)"] {
            XCTAssertEqual(ids(#"<img src="cid:a" style="\#(style)">"#), [], style)
        }
        XCTAssertEqual(ids(#"<img src="cid:a" width="1" height="1">"#), [], "a tracking-pixel size")
        XCTAssertEqual(ids(#"<img src="cid:a" style="max-width:100%;border:0">"#), ["a"], "an ordinary photo")
    }

    /// Third review: an allow-list, failing closed, so no unread value or unlisted property passes.
    func testOnlyAnOrdinaryPhotosStylePasses() {
        for style in ["opacity:1e-9", "opacity:0.5", "width:calc(1px - 1px)", "width:var(--w)", "margin-left:-9999px",
                      "position:absolute", "text-indent:-999px", "overflow:hidden", "display:contents",
                      "width:\\31 px", "height:1px", "left:0"] {
            XCTAssertEqual(ids(#"<img src="cid:a" style="\#(style)">"#), [], style)
        }
        for attrs in [#"width="1e3""#, #"width="-5""#, #"height="calc(1)""#] {
            XCTAssertEqual(ids("<img src=\"cid:a\" \(attrs)>"), [], attrs)
        }
        for ok in [#"<img src="cid:a" width="562" height="421">"#,
                   #"<img src="cid:a" style="width: 320px; height: 240px; border: 1px solid #ccc; margin: 0 auto; display: block">"#,
                   #"<img src="cid:a" style="width:5.0in;height:3.0in">"#,
                   #"<img src="cid:a" style="max-width:100%;height:auto;vertical-align:middle">"#] {
            XCTAssertEqual(ids(ok), ["a"], ok)
        }
    }

    func testCommentsEndWhereABrowserEndsThem() {
        XCTAssertEqual(ids(#"<!--><img src="cid:a">"#), ["a"], "<!--> is an empty comment")
        XCTAssertEqual(ids(#"<!-- x --!><img src="cid:b">"#), ["b"], "--!> ends one too")
    }

    /// Fourth review: the markup is read as a browser's tokenizer reads it.
    func testAnImgThatIsNotAnElementIsNotAPhoto() {
        XCTAssertEqual(ids(#"<p title="<img src='cid:a'>">x</p><img src="cid:b">"#), ["b"], "inside an attribute value")
        XCTAssertEqual(ids(#"<textarea><img src="cid:a"></textarea><img src="cid:b">"#), ["b"], "inside raw text")
        XCTAssertEqual(ids(#"<style>/* <img src="cid:a"> */</style><img src="cid:b">"#), ["b"])
        XCTAssertEqual(ids(#"<div title="<!--"><img src="cid:b"></div>"#), ["b"], "<!-- in an attribute starts no comment")
        XCTAssertEqual(ids(#"<img src="cid:a" style="margin:500px">"#), [], "pushed out of sight")
    }

    /// Someone else's email with a stylesheet gives no photos to a quote (a rule could hide any of
    /// them); the user's own reopened draft keeps them.
    func testAStylesheetMeansNoQuotedPhotos() {
        let html = #"<style>.x{display:none}</style><img class="x" src="cid:a">"#
        XCTAssertEqual(RichTextImport.contentIDs(in: html, quoting: true), [])
        XCTAssertEqual(RichTextImport.contentIDs(in: html, quoting: false), ["a"])
        XCTAssertEqual(RichTextImport.contentIDs(in: #"<link rel="stylesheet" href="x"><img src="cid:a">"#, quoting: true), [])
        XCTAssertEqual(RichTextImport.contentIDs(in: #"<!-- <style> --><img src="cid:a">"#, quoting: true), ["a"],
                       "a <style> inside a comment is not one")
    }

    /// Fifth review: where a quote's markup holds anything this cannot follow exactly as a browser
    /// would, no photo is quoted (fail closed); the user's own draft keeps them.
    func testAnythingExoticMeansNoQuotedPhotos() {
        for html in [#"<script>x</script><img src="cid:a">"#, #"<template><img src="cid:a"></template>"#,
                     #"<title>x</title><img src="cid:a">"#, #"<svg><![CDATA[x]]></svg><img src="cid:a">"#,
                     #"<math></math><img src="cid:a">"#, #"<plaintext><img src="cid:a">"#] {
            XCTAssertEqual(RichTextImport.contentIDs(in: html, quoting: true), [], html)
        }
        XCTAssertEqual(RichTextImport.contentIDs(in: #"<title>x</title><img src="cid:a">"#, quoting: false), ["a"])
    }

    func testTagsAreReadByHTMLsOwnRules() {
        XCTAssertEqual(ids("<\u{00C9}mg src=\"cid:a\"><img src=\"cid:b\">"), ["b"], "only an ASCII letter starts a tag")
        XCTAssertEqual(ids(#"</ <img src="cid:a">><img src="cid:b">"#), ["b"], "</ then a non-letter is a bogus comment")
        XCTAssertEqual(ids("<img\u{00A0}src=\"cid:a\">"), [], "a no-break space is not HTML whitespace")
        XCTAssertEqual(ids(#"<textarea></textareax><img src="cid:a"></textarea><img src="cid:b">"#, ), ["b"],
                       "a raw-text element ends only at its exact end tag")
    }

    /// Sixth review: `srcset` and <picture> show another image than the cid: one.
    func testAnotherShownImageMeansNoQuotedPhoto() {
        XCTAssertEqual(ids(#"<img src="cid:a" srcset="https://x/1.png 1x">"#), [])
        XCTAssertEqual(RichTextImport.contentIDs(in: #"<picture><source srcset="https://x"><img src="cid:a"></picture>"#, quoting: true), [])
    }

    /// Seventh review: an allow-list of elements, so any that could replace or hide its children
    /// means no quoted photo.
    func testOnlyOrdinaryMailElementsAllowQuotedPhotos() {
        for tag in ["object", "embed", "video", "audio", "canvas", "details", "dialog", "select", "frameset", "marquee", "custom-x"] {
            XCTAssertEqual(RichTextImport.contentIDs(in: "<\(tag)></\(tag)><img src=\"cid:a\">", quoting: true), [], tag)
        }
        XCTAssertEqual(RichTextImport.contentIDs(in: #"<html><body><div dir="ltr"><p>Hi <b>there</b></p><table><tr><td><img src="cid:a" width="300"></td></tr></table></div></body></html>"#,
                                                 quoting: true), ["a"], "ordinary Gmail-shaped mail quotes its photo")
    }
}

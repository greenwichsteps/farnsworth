import XCTest
@testable import FarnsworthUI
import MailStore

/// The printable conversation document (GRE-189).
final class PrintDocumentTests: XCTestCase {
    private func message(_ id: String, sender: String = "Ada", address: String = "ada@x.com",
                         date: String = "Sep 7, 2026 at 12:03 PM",
                         to: [Person] = [], cc: [Person] = [],
                         body: RenderBody = .html("<p>hi</p>"),
                         policy: ImagePolicy = .embeddedOnly) -> ReadingMessage {
        ReadingMessage(id: id, accountId: Account.migratedID, sender: sender, senderAddress: address,
                       senderAddressDisplay: address,
                       date: date, dateCompact: "", snippet: "", isUnread: false,
                       isStarred: false, isSent: false, isDraft: false, isInTrash: false,
                       to: to, cc: cc, bcc: [],
                       body: body, attachments: [],
                       isInSpam: false, hasRemoteImages: false, imagePolicy: policy)
    }

    /// Security review, 2026-12-08: one document-wide policy, remote if ANY message allowed it, let a
    /// stranger's tracking pixel load when a thread holding the user's own reply (always remote-allowed)
    /// was printed. Remote images print only when EVERY message allows them.
    func testAConversationPrintsRemoteImagesOnlyWhenEveryMessageAllowsThem() {
        let own = message("m1", policy: .remoteAllowed)
        let stranger = message("m2", body: .html(#"<img src="https://tracker.example/p.gif">"#))
        XCTAssertEqual(PrintDocument.imagePolicy(for: [own, stranger]), .embeddedOnly)
        XCTAssertEqual(PrintDocument.imagePolicy(for: [own, own]), .remoteAllowed)
        XCTAssertEqual(PrintDocument.imagePolicy(for: []), .embeddedOnly)
        let printed = html([own, stranger], policy: PrintDocument.imagePolicy(for: [own, stranger]))
        XCTAssertTrue(printed.contains(EmailSanitizer.csp(for: .embeddedOnly)))
    }

    private func html(_ messages: [ReadingMessage], subject: String = "Quarterly",
                      policy: ImagePolicy = .embeddedOnly) -> String {
        PrintDocument.html(subject: subject, messages: messages, imagePolicy: policy)
    }

    // MARK: completeness — the thing a printed record must not get wrong

    func testEveryMessageIsPrinted() {
        let out = html([message("m1", sender: "Ada"),
                        message("m2", sender: "Grace"),
                        message("m3", sender: "Katherine")])
        for who in ["Ada", "Grace", "Katherine"] {
            XCTAssertTrue(out.contains(who), "\(who)'s message is missing from the printout")
        }
        XCTAssertEqual(out.components(separatedBy: "<article>").count - 1, 3)
    }

    /// The pane hides quoted history behind a "•••" because a screen scrolls; paper does not have that
    /// problem, and a reply printed without its context is a worse record than one with it.
    func testQuotedHistoryIsPrintedRatherThanTrimmedAway() {
        let body = RenderBody.html("<p>my reply</p><blockquote>the original</blockquote>")
        let out = html([message("m1", body: body)])
        XCTAssertTrue(out.contains("the original"), "the printout used the trimmed body")
    }

    func testAPlainBodysQuotedHistoryIsPrintedToo() {
        let out = html([message("m1", body: .plain(visible: "my reply", quoted: "> the original"))])
        XCTAssertTrue(out.contains("my reply"))
        XCTAssertTrue(out.contains("&gt; the original"))
    }

    func testTheSubjectHeadsThePage() {
        XCTAssertTrue(html([message("m1")], subject: "Quarterly").contains("Quarterly"))
    }

    /// An override left open in the name would print the address beside it backwards (review 7 #3).
    func testANameCannotReorderThePrintedAddress() {
        let page = html([message("m1", sender: "Ada\u{202E}\u{2067}", address: "\u{202E}ada@x.com")])
        XCTAssertTrue(page.contains("Ada <span class=\"addr\">&lt;ada@x.com&gt;</span>"), page)
    }

    func testTheSenderAddressAndDateArePrinted() {
        let out = html([message("m1", sender: "Ada", address: "ada@x.com", date: "Sep 7, 2026")])
        XCTAssertTrue(out.contains("ada@x.com"))
        XCTAssertTrue(out.contains("Sep 7, 2026"))
    }

    func testRecipientsArePrintedWhenThereAreAny() {
        let out = html([message("m1", to: [Person(name: "Grace", address: "g@x.com")],
                                cc: [Person(name: "Kay", address: "k@x.com")])])
        XCTAssertTrue(out.contains("To:"))
        XCTAssertTrue(out.contains("Grace"))
        XCTAssertTrue(out.contains("Cc:"))
        XCTAssertTrue(out.contains("Kay"))
    }

    /// An empty Cc must not print an empty "Cc:" label on every message in the thread.
    func testAnEmptyRecipientLineIsOmitted() {
        XCTAssertFalse(html([message("m1")]).contains("Cc:"))
    }

    /// A person with no display name still has to be identifiable.
    func testARecipientWithNoNameFallsBackToTheirAddress() {
        let out = html([message("m1", to: [Person(name: "", address: "nobody@x.com")])])
        XCTAssertTrue(out.contains("nobody@x.com"))
    }

    // MARK: it is still sender HTML, in a web view

    func testAScriptInASenderBodyDoesNotSurviveIntoThePrintout() {
        let out = html([message("m1", body: .html("<p>hi</p><script>alert(1)</script>"))])
        XCTAssertFalse(out.contains("<script"), "a script reached the print document")
        XCTAssertFalse(out.contains("alert(1)"))
    }

    func testAnEventHandlerDoesNotSurviveEither() {
        let out = html([message("m1", body: .html("<p onclick=\"steal()\">hi</p>"))])
        XCTAssertFalse(out.contains("onclick"))
    }

    /// Plain text is not markup. A message containing "<b>" prints as "<b>", it does not turn the rest
    /// of the page bold.
    func testAPlainBodyIsEscapedRatherThanInterpreted() {
        let out = html([message("m1", body: .plain(visible: "use <b>bold</b> & care", quoted: nil))])
        XCTAssertTrue(out.contains("&lt;b&gt;bold&lt;/b&gt; &amp; care"))
        XCTAssertFalse(out.contains("<b>bold</b>"))
    }

    func testTheSubjectIsEscapedToo() {
        XCTAssertTrue(html([message("m1")], subject: "<script>x</script>")
            .contains("&lt;script&gt;x&lt;/script&gt;"))
    }

    func testASendersNameIsEscaped() {
        let out = html([message("m1", sender: "<img src=x>")])
        XCTAssertTrue(out.contains("&lt;img src=x&gt;"))
    }

    /// One document, not several nested ones: concatenating full documents would be malformed and
    /// would carry a Content-Security-Policy meta per message.
    func testItIsOneDocumentHoweverManyMessages() {
        let out = html([message("m1"), message("m2"), message("m3")])
        XCTAssertEqual(out.components(separatedBy: "<!doctype html>").count - 1, 1)
        XCTAssertEqual(out.components(separatedBy: "Content-Security-Policy").count - 1, 1)
    }

    /// The printout shows the images the user was looking at: embedded always, remote only where they
    /// had allowed them. Same policy, same CSP as the pane.
    func testTheImagePolicyMatchesTheOneThePaneWasUsing() {
        XCTAssertTrue(html([message("m1")], policy: .embeddedOnly).contains("img-src data:"))
        let allowed = html([message("m1")], policy: .remoteAllowed)
        XCTAssertTrue(allowed.contains("img-src data: https:"))
    }

    func testAnEmptyConversationStillProducesAValidDocument() {
        let out = html([])
        XCTAssertTrue(out.hasPrefix("<!doctype html>"))
        XCTAssertTrue(out.hasSuffix("</html>"))
        XCTAssertFalse(out.contains("<article>"))
    }
}

/// The sanitizer refactor GRE-189 needed, proved rather than asserted.
final class SanitizerFragmentParityTests: XCTestCase {
    /// `stripped` was extracted out of `document` so printing could concatenate several bodies into one
    /// page. This file is a security surface, so the extraction is pinned: for every hostile input the
    /// suite knows about, `document` must still be exactly the wrapper around `stripped`.
    func testDocumentIsExactlyItsWrapperAroundStripped() {
        let corpus = [
            "<p>plain</p>",
            "<script>alert(1)</script><p>after</p>",
            "<SCRIPT SRC=//evil>x</SCRIPT>",
            "<iframe src=//evil></iframe>",
            "<object data=x></object><embed src=x>",
            "<form action=//evil><input></form>",
            "<applet code=x></applet>",
            "<link rel=stylesheet href=//evil>",
            "<base href=//evil>",
            "<meta http-equiv=\"refresh\" content=\"0;url=//evil\">",
            "<p onclick=\"steal()\" ONMOUSEOVER='x'>hi</p>",
            "<a href=\"javascript:alert(1)\">go</a>",
            "<img src=x onerror=alert(1)>",
            "",
            "<p>unicode ✉ and &amp; entities</p>",
        ]
        for raw in corpus {
            for policy in [ImagePolicy.embeddedOnly, .remoteAllowed] {
                let expected = "<!doctype html><html><head><meta charset=\"utf-8\">"
                    + "<meta http-equiv=\"Content-Security-Policy\" content=\"\(EmailSanitizer.csp(for: policy))\">"
                    + "<style>\(EmailSanitizer.baseStyle)</style></head><body>"
                    + EmailSanitizer.stripped(raw) + "</body></html>"
                XCTAssertEqual(EmailSanitizer.document(fromEmailHTML: raw, imagePolicy: policy), expected,
                               "document and stripped disagree on: \(raw)")
            }
        }
    }
}

/// Naming a PDF export after the conversation (GRE-442).
@MainActor
final class ExportFileNameTests: XCTestCase {
    func testTheSubjectBecomesTheFileName() {
        XCTAssertEqual(ConversationPrinter.fileName(for: "Quarterly review"), "Quarterly review.pdf")
    }

    /// A subject is a mail header, not a file name. "/" is a directory separator on this file system
    /// and ":" is one in the Finder's presentation of it, so a subject containing either would land
    /// the save panel somewhere the user did not choose, or fail.
    func testPathSeparatorsAreReplacedRatherThanPassedThrough() {
        XCTAssertEqual(ConversationPrinter.fileName(for: "Q3/Q4: plan"), "Q3-Q4- plan.pdf")
    }

    /// An empty subject is ordinary mail, not an error, and ".pdf" alone is a hidden file.
    func testAnEmptySubjectFallsBackToAName() {
        XCTAssertEqual(ConversationPrinter.fileName(for: ""), "Conversation.pdf")
        XCTAssertEqual(ConversationPrinter.fileName(for: "   "), "Conversation.pdf")
    }

    /// Mail subjects run long and file systems do not: 255 bytes is the limit on APFS, and a subject
    /// can exceed it on its own.
    func testAVeryLongSubjectIsTruncated() {
        let name = ConversationPrinter.fileName(for: String(repeating: "a", count: 400))
        XCTAssertEqual(name.count, 84, "80 characters plus \".pdf\"")
        XCTAssertTrue(name.hasSuffix(".pdf"))
    }

    func testTheExtensionIsAlwaysPresent() {
        for subject in ["plain", "", "with.dots", "ends.pdf"] {
            XCTAssertTrue(ConversationPrinter.fileName(for: subject).hasSuffix(".pdf"), subject)
        }
    }
}

import XCTest
@testable import FarnsworthUI

final class QuotedTextTests: XCTestCase {
    func testPlainOnWroteAttribution() {
        let text = "Thanks, that works.\n\nOn Mon, Jan 5, 2026 at 9:00 AM, Jane <j@x.com> wrote:\n> the original\n> more"
        let r = QuotedText.splitPlain(text)
        XCTAssertEqual(r.visible, "Thanks, that works.")
        XCTAssertNotNil(r.quoted)
        XCTAssertTrue(r.quoted!.hasPrefix("On Mon"))
    }

    func testPlainWrappedAttribution() {
        let text = "Reply body.\n\nOn Mon, Jan 5, 2026 at 9:00 AM\nJane <j@x.com> wrote:\n> original"
        let r = QuotedText.splitPlain(text)
        XCTAssertEqual(r.visible, "Reply body.")
        XCTAssertNotNil(r.quoted)
    }

    func testPlainCaretQuote() {
        let text = "See below.\n> quoted line one\n> quoted line two"
        let r = QuotedText.splitPlain(text)
        XCTAssertEqual(r.visible, "See below.")
        XCTAssertEqual(r.quoted, "> quoted line one\n> quoted line two")
    }

    func testPlainOriginalMessageDivider() {
        let text = "My reply.\n\n-----Original Message-----\nFrom: a@b.com\nsubject etc"
        let r = QuotedText.splitPlain(text)
        XCTAssertEqual(r.visible, "My reply.")
        XCTAssertTrue(r.quoted!.hasPrefix("-----Original Message-----"))
    }

    func testPlainNoQuote() {
        let text = "Just a short note with no reply history."
        let r = QuotedText.splitPlain(text)
        XCTAssertEqual(r.visible, "Just a short note with no reply history.")
        XCTAssertNil(r.quoted)
    }

    // The HTML cases moved to EmailQuoteFoldTests (GRE-275): the reading pane now finds the quote in
    // the email's DOM instead of cutting the HTML string.
}

/// Quote-detection hardening (GRE-275): the attribution in the languages Gmail writes it in, a run of
/// quoted lines rather than a single one, and Outlook's header block.
final class QuotedTextHardeningTests: XCTestCase {
    private func split(_ s: String) -> (visible: String, quoted: String?) { QuotedText.splitPlain(s) }

    // MARK: the attribution follows the SENDER's language, not the reader's

    /// Each of these is what Gmail actually writes above quoted history in that locale. Without them
    /// the whole thread rendered as body text and grew with every round.
    func testTheAttributionIsFoundInEveryLanguageGmailWritesIt() {
        let cases: [(String, String)] = [
            ("English", "On Tue, 5 May 2026 at 10:00, Ada <a@x.com> wrote:"),
            ("German", "Am Di., 5. Mai 2026 um 10:00 Uhr schrieb Ada <a@x.com>:"),
            ("French", "Le mar. 5 mai 2026 à 10:00, Ada <a@x.com> a écrit :"),
            ("Spanish", "El mar, 5 may 2026 a las 10:00, Ada <a@x.com> escribió:"),
            ("Portuguese", "Em ter., 5 de mai. de 2026 às 10:00, Ada <a@x.com> escreveu:"),
            ("Italian", "Il giorno mar 5 mag 2026 alle ore 10:00 Ada <a@x.com> ha scritto:"),
            ("Dutch", "Op di 5 mei 2026 om 10:00 schreef Ada <a@x.com>:"),
        ]
        for (language, attribution) in cases {
            let body = "My reply.\n\n\(attribution)\n> the original\n"
            let out = split(body)
            XCTAssertEqual(out.visible, "My reply.", "\(language): the reply was not isolated")
            XCTAssertNotNil(out.quoted, "\(language): the quote was not detected")
            XCTAssertTrue(out.quoted?.contains(attribution) == true,
                          "\(language): the cut did not start at the attribution")
        }
    }

    /// The opening words are ordinary: "El" and "Il" and "On" appear constantly in real prose. The
    /// verb is what makes a pattern specific, so prose that opens a line with one must not cut.
    func testOrdinaryProseStartingWithThoseWordsIsNotAnAttribution() {
        for line in ["On Monday I will send the deck.",
                     "El Niño is the topic.",
                     "Il faut voir.",
                     "Am I right that this ships Friday?",
                     "Le menu is attached.",
                     "Op de agenda staat niets.",
                     "Em breve falamos."] {
            XCTAssertNil(split("\(line)\n\nMore of my own writing.").quoted,
                         "cut on ordinary prose: \(line)")
        }
    }

    // MARK: a RUN of quoted lines, never a single one

    /// The over-trim this issue names. A markdown blockquote, a shell prompt or a pasted diff in the
    /// user's OWN writing used to hide everything after it behind the "•••".
    func testALoneCaretLineInTheUsersOwnWritingDoesNotCut() {
        let body = "As you said:\n\n> one line I am quoting inline\n\nand here is the rest of my point."
        let out = split(body)
        XCTAssertNil(out.quoted, "a single quoted line hid the rest of the message")
        XCTAssertTrue(out.visible.contains("the rest of my point"))
    }

    func testTwoConsecutiveQuotedLinesDoCut() {
        let out = split("My reply.\n\n> the original\n> continues here\n")
        XCTAssertEqual(out.visible, "My reply.")
        XCTAssertTrue(out.quoted?.hasPrefix("> the original") == true)
    }

    /// Indented quoting, which is what a second round of replies produces.
    func testIndentedQuotedLinesStillCut() {
        let out = split("Reply.\n\n  > deeper\n  > still deeper\n")
        XCTAssertEqual(out.visible, "Reply.")
        XCTAssertNotNil(out.quoted)
    }

    /// Under-trimming is the deliberate direction of the trade: showing a line of quoted text is a
    /// smaller failure than hiding a page of written text.
    func testAGenuineSingleLineQuoteIsShownRatherThanHidden() {
        XCTAssertNil(split("> yes\n\nAgreed.").quoted)
    }

    // MARK: Outlook's header block

    /// Modern Outlook writes this INSTEAD of "-----Original Message-----" in most replies.
    func testOutlooksHeaderBlockIsFound() {
        let body = """
        Sounds good.

        From: Ada <a@x.com>
        Sent: Tuesday, 5 May 2026 10:00
        To: Grace <g@x.com>
        Subject: Re: plan

        the original text
        """
        let out = split(body)
        XCTAssertEqual(out.visible, "Sounds good.")
        XCTAssertTrue(out.quoted?.hasPrefix("From: Ada") == true)
    }

    func testTheDateSpellingIsFoundToo() {
        let body = "Reply.\n\nFrom: Ada\nDate: 5 May 2026\nSubject: x\n\noriginal"
        XCTAssertEqual(split(body).visible, "Reply.")
    }

    /// "From:" on its own is far too common in ordinary prose to cut on.
    func testABareFromLineIsNotAQuotedHeader() {
        let body = "From: the numbers look wrong.\n\nCan you check them before Friday?"
        XCTAssertNil(split(body).quoted)
    }

    /// The earliest boundary still wins, whichever kind found it.
    func testTheEarliestBoundaryWins() {
        let body = "Reply.\n\nOn Tue, Ada wrote:\n> a\n> b\n\n-----Original Message-----\nolder"
        let out = split(body)
        XCTAssertEqual(out.visible, "Reply.")
        XCTAssertTrue(out.quoted?.hasPrefix("On Tue, Ada wrote:") == true)
    }

    /// The safe fallback is unchanged: no boundary means the whole body is visible and the UI shows
    /// no toggle at all.
    func testABodyWithNoQuoteIsUntouched() {
        let out = split("Just a note.\n\nNothing quoted here.")
        XCTAssertNil(out.quoted)
        XCTAssertEqual(out.visible, "Just a note.\n\nNothing quoted here.")
    }
}

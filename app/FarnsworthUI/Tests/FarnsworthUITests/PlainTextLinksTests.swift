import XCTest
@testable import FarnsworthUI

/// A plain-text email showed its URLs and addresses as unlinked text, where another Mac mail app links them
/// (founder, 2026-12-05, a plain-only notification email).
final class PlainTextLinksTests: XCTestCase {
    private func links(_ text: String) -> [(String, URL)] {
        let a = PlainTextLinks.attributed(text)
        return a.runs.compactMap { run in run.link.map { (String(a[run.range].characters), $0) } }
    }

    func testAWebAddressBecomesALink() {
        let found = links("Manage your settings at https://example.com/settings today.")
        XCTAssertEqual(found.map(\.0), ["https://example.com/settings"])
        XCTAssertEqual(found.first?.1, URL(string: "https://example.com/settings"))
    }

    func testAnEmailAddressBecomesAMailtoLink() {
        let found = links("Questions? Write to support@example.com.")
        XCTAssertEqual(found.map(\.0), ["support@example.com"])
        XCTAssertEqual(found.first?.1, URL(string: "mailto:support@example.com"))
    }

    func testABareWwwAddressIsLinkedOverHTTPS() {
        XCTAssertEqual(links("see www.example.com").first?.1.scheme, "https")
    }

    /// macOS 26 and earlier give a bare address `http`, macOS 27 `https`; this asks the rule itself, so any Mac checks it.
    func testOnlyAnAddressWrittenWithHTTPOpensOverHTTP() throws {
        let http = try XCTUnwrap(URL(string: "http://www.example.com/a?b=1"))
        XCTAssertEqual(PlainTextLinks.destination(http, written: "www.example.com/a?b=1").absoluteString,
                       "https://www.example.com/a?b=1")
        XCTAssertEqual(PlainTextLinks.destination(http, written: "HTTP://www.example.com/a?b=1"), http)
        let mail = try XCTUnwrap(URL(string: "mailto:support@example.com"))
        XCTAssertEqual(PlainTextLinks.destination(mail, written: "support@example.com"), mail)
    }

    /// The same schemes an HTML email's links may open (`EmailWebView.decide`), nothing else.
    func testOnlyWebAndMailLinksAreMade() {
        XCTAssertTrue(links("ftp://example.com/file and file:///etc/hosts").isEmpty)
    }

    func testTheTextItselfIsUnchanged() {
        let text = "Hi,\nvisit https://example.com or mail a@b.co\n\nThanks"
        XCTAssertEqual(String(PlainTextLinks.attributed(text).characters), text)
    }

    func testTextWithNoLinksHasNone() {
        XCTAssertTrue(links("Nothing to see here.").isEmpty)
    }
}

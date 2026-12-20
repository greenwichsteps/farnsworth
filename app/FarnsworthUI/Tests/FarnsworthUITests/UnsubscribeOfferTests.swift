import XCTest
@testable import FarnsworthUI

/// GRE-574: what a sender's List-Unsubscribe (RFC 2369) and List-Unsubscribe-Post (RFC 8058) offer.
final class UnsubscribeOfferTests: XCTestCase {
    private let oneClick = "List-Unsubscribe=One-Click"

    func testHTTPSWithThePostHeaderIsOneClick() throws {
        let o = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: "<https://list.example/u?t=1>", post: oneClick))
        XCTAssertEqual(o.oneClick, URL(string: "https://list.example/u?t=1"))
        XCTAssertEqual(o.best, .oneClick(URL(string: "https://list.example/u?t=1")!))
    }

    func testHTTPSWithoutThePostHeaderIsAWebPage() throws {
        let o = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: "<https://list.example/u>", post: ""))
        XCTAssertNil(o.oneClick)
        XCTAssertEqual(o.best, .web(URL(string: "https://list.example/u")!))
    }

    /// The Post header names the https URI; with only a mailto there is nothing to POST to.
    func testThePostHeaderWithoutAnHTTPSURIIsNotOneClick() throws {
        let o = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: "<mailto:u@list.example>", post: oneClick))
        XCTAssertNil(o.oneClick)
        XCTAssertEqual(o.best, .email(UnsubscribeEmail(to: "u@list.example", subject: "unsubscribe", body: "unsubscribe")))
    }

    func testTheFounderOrderOneClickThenEmailThenWeb() throws {
        let header = "<mailto:u@list.example?subject=stop>, <https://list.example/u>"
        let withPost = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: header, post: oneClick))
        XCTAssertEqual(withPost.best, .oneClick(URL(string: "https://list.example/u")!))
        let without = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: header, post: nil))
        XCTAssertEqual(without.best, .email(UnsubscribeEmail(to: "u@list.example", subject: "stop", body: "unsubscribe")))
        // Reversed order in the header changes nothing: the founder's order, not the sender's, decides.
        let reversed = try XCTUnwrap(UnsubscribeOffer.parse(
            listUnsubscribe: "<https://list.example/u>, <mailto:u@list.example?subject=stop>", post: nil))
        XCTAssertEqual(reversed.best, without.best)
    }

    func testTheFallbackAfterAFailedOneClick() throws {
        let both = try XCTUnwrap(UnsubscribeOffer.parse(
            listUnsubscribe: "<https://list.example/u>, <mailto:u@list.example>", post: oneClick))
        XCTAssertEqual(both.fallback(after: both.best),
                       .email(UnsubscribeEmail(to: "u@list.example", subject: "unsubscribe", body: "unsubscribe")))
        let webOnly = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: "<https://list.example/u>", post: oneClick))
        XCTAssertEqual(webOnly.fallback(after: webOnly.best), .web(URL(string: "https://list.example/u")!))
        let email = try XCTUnwrap(both.email)
        XCTAssertNil(both.fallback(after: .email(email)), "an email has no fallback: it is queued, not refused")
    }

    func testWhitespaceAndFoldingAreIgnored() throws {
        let folded = "<mailto:u@list.example>,\r\n\t<https://list.example/\r\n  very/long/path>"
        let o = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: folded, post: " \(oneClick) "))
        XCTAssertEqual(o.oneClick, URL(string: "https://list.example/very/long/path"))
        XCTAssertEqual(o.email?.to, "u@list.example")
        let spaced = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: "  < https://list.example/u >  ", post: nil))
        XCTAssertEqual(spaced.web, URL(string: "https://list.example/u"))
    }

    func testSchemeAndPostValueAreCaseInsensitive() throws {
        let o = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: "<HTTPS://List.Example/U>, <MAILTO:u@list.example>",
                                                     post: "list-unsubscribe=one-click"))
        XCTAssertEqual(o.oneClick?.scheme, "https", "the scheme is normalised for the request")
        XCTAssertEqual(o.oneClick?.host?.lowercased(), "list.example")
        XCTAssertEqual(o.email?.to, "u@list.example")
    }

    func testAPostValueThatIsNotExactlyOneClickIsNot() throws {
        let o = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: "<https://list.example/u>",
                                                     post: "List-Unsubscribe=One-Click-Maybe"))
        XCTAssertNil(o.oneClick)
    }

    func testDangerousAndPlaintextSchemesAreRejected() {
        for bad in ["<javascript:alert(1)>", "<data:text/html,hi>", "<http://list.example/u>",
                    "<file:///etc/passwd>", "<ftp://list.example/u>", "<x-apple-helpviewer://x>"] {
            XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: bad, post: oneClick), bad)
        }
        let mixed = UnsubscribeOffer.parse(listUnsubscribe: "<javascript:alert(1)>, <https://list.example/u>", post: nil)
        XCTAssertEqual(mixed?.web, URL(string: "https://list.example/u"), "a bad entry does not spoil a good one")
    }

    func testHTTPSWithUserInfoOrNoHostIsRejected() {
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<https://bank.example@evil.example/u>", post: oneClick))
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<https://user:pw@list.example/u>", post: oneClick))
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<https:///u>", post: oneClick))
    }

    /// RFC 2369 requires the brackets; a bare string is how a malformed header looks.
    func testURIsOutsideBracketsAreIgnored() {
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "https://list.example/u", post: oneClick))
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "mailto:u@list.example", post: nil))
    }

    func testAnOverLongURIIsIgnored() {
        let long = "https://list.example/" + String(repeating: "a", count: 2_100)
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<\(long)>", post: oneClick))
    }

    func testTheFirstOfEachSchemeWins() throws {
        let o = try XCTUnwrap(UnsubscribeOffer.parse(
            listUnsubscribe: "<https://one.example/u>, <mailto:a@one.example>, <https://two.example/u>, <mailto:b@two.example>",
            post: oneClick))
        XCTAssertEqual(o.oneClick?.host, "one.example")
        XCTAssertEqual(o.email?.to, "a@one.example")
    }

    /// A hostile header must not turn one click into mail to third parties: the first address only,
    /// and Cc and Bcc are ignored.
    func testAnUnsubscribeEmailGoesToTheFirstAddressAlone() throws {
        let o = try XCTUnwrap(UnsubscribeOffer.parse(
            listUnsubscribe: "<mailto:u@list.example,victim@else.example?cc=c@else.example&bcc=b@else.example&to=t@else.example&subject=Remove%20me&body=Please%0D%0Aremove>",
            post: nil))
        XCTAssertEqual(o.email, UnsubscribeEmail(to: "u@list.example", subject: "Remove me", body: "Please remove"), "one line, as the confirmation shows it (GRE-590)")
    }

    func testAnEmailSubjectIsOneLineAndBothAreCapped() throws {
        let o = try XCTUnwrap(UnsubscribeOffer.parse(
            listUnsubscribe: "<mailto:u@list.example?subject=a%0D%0ABcc:%20x@evil.example>", post: nil))
        let email = try XCTUnwrap(o.email)
        XCTAssertFalse(email.subject.contains("\n") || email.subject.contains("\r"))
        // Review M3: the body is capped at 200 characters.
        let longBody = try XCTUnwrap(UnsubscribeOffer.parse(
            listUnsubscribe: "<mailto:u@list.example?body=\(String(repeating: "b", count: 1_000))>", post: nil))
        XCTAssertEqual(longBody.email?.body.count, 200)
        let longSubject = try XCTUnwrap(UnsubscribeOffer.parse(
            listUnsubscribe: "<mailto:u@list.example?subject=\(String(repeating: "s", count: 500))>", post: nil))
        XCTAssertEqual(longSubject.email?.subject.count, 200)
    }

    func testAMailtoWithNoAddressIsRejected() {
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<mailto:?subject=unsubscribe>", post: nil))
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<mailto:not-an-address>", post: nil))
    }

    /// Review M2: the recipient must be a bare addr-spec, after percent-decoding.
    func testTheRecipientMustBeAPlainAddress() {
        for bad in ["a@b@list.example", "%22Name%22%20%3Cu@list.example%3E", "u@list.example%3Bx",
                    "(c)u@list.example", "u@[127.0.0.1]", "u\\@list.example", "@list.example", "u@",
                    "u@list.example%0D%0ABcc:x@evil.example", "route:u@list.example"] {
            XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<mailto:\(bad)>", post: nil)?.email, bad)
        }
        XCTAssertEqual(UnsubscribeOffer.parse(listUnsubscribe: "<mailto:leave+t0k3n@list.example>", post: nil)?.email?.to,
                       "leave+t0k3n@list.example")
    }

    func testNothingUsableIsNil() {
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: nil, post: oneClick))
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "", post: oneClick))
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<>", post: nil))
    }
}

import XCTest
@testable import MailStore

final class AddressParserTests: XCTestCase {
    func testBareEmail() {
        XCTAssertEqual(AddressParser.parse("a@b.com"), [EmailAddress(name: nil, email: "a@b.com")])
    }
    func testNameAndAngleEmail() {
        XCTAssertEqual(AddressParser.parse("Bob <b@z.com>"), [EmailAddress(name: "Bob", email: "b@z.com")])
    }
    func testMultipleAddresses() {
        XCTAssertEqual(AddressParser.emails("a@b.com, c@d.com"), ["a@b.com", "c@d.com"])
    }
    func testQuotedNameWithCommaIsOneAddress() {
        let r = AddressParser.parse("\"Doe, John\" <j@x.com>")
        XCTAssertEqual(r, [EmailAddress(name: "Doe, John", email: "j@x.com")])   // NOT split on the inner comma
    }
    func testMixedListWithQuotedComma() {
        let r = AddressParser.parse("\"Doe, John\" <j@x.com>, plain@y.com, Bob <b@z.com>")
        XCTAssertEqual(r, [EmailAddress(name: "Doe, John", email: "j@x.com"),
                           EmailAddress(name: nil, email: "plain@y.com"),
                           EmailAddress(name: "Bob", email: "b@z.com")])
    }
    /// GRE-512 Task 5: a typed list becomes one canonical entry per recipient, the quoted comma kept
    /// inside its display name rather than splitting it into two recipients.
    func testRecipientsAreOneCanonicalEntryPerAddress() {
        XCTAssertEqual(AddressParser.recipients("\"Doe, John\" <j@x.com>,  plain@y.com , Bob <b@z.com>"),
                       ["\"Doe, John\" <j@x.com>", "plain@y.com", "Bob <b@z.com>"])
        XCTAssertEqual(AddressParser.recipients("  "), [])
    }
    func testWhitespaceTrimmed() {
        XCTAssertEqual(AddressParser.emails("  spaced@x.com  ,  next@y.com "), ["spaced@x.com", "next@y.com"])
    }
    func testEmptyAndBlankDropped() {
        XCTAssertEqual(AddressParser.parse(""), [])
        XCTAssertEqual(AddressParser.parse("   ,  , "), [])
    }
    func testAngleOnlyNoName() {
        XCTAssertEqual(AddressParser.parse("<a@b.com>"), [EmailAddress(name: nil, email: "a@b.com")])
    }
    func testEmptyAnglesDropped() {
        XCTAssertEqual(AddressParser.parse("Name <>"), [])           // no addr-spec
    }
    func testTwoQuotedCommaAddresses() {
        XCTAssertEqual(AddressParser.emails("\"a, b\" <x@y.com>, \"c, d\" <z@w.com>"), ["x@y.com", "z@w.com"])
    }
    func testEscapedQuoteInName() {
        let r = AddressParser.parse("\"Jo \\\"Q\\\" Doe\" <j@x.com>")
        XCTAssertEqual(r, [EmailAddress(name: "Jo \"Q\" Doe", email: "j@x.com")])
    }
    func testQuotedNameContainingAngles() {
        // A display name with angle brackets is RFC-legal only when quoted; the addr-spec's angles
        // are the ones OUTSIDE the quoted name.
        let r = AddressParser.parse("\"Bob <VIP>\" <bob@x.com>")
        XCTAssertEqual(r, [EmailAddress(name: "Bob <VIP>", email: "bob@x.com")])
    }
    func testFormatRoundTripsQuotedAngles() {
        let a = EmailAddress(name: "Bob <VIP>", email: "bob@x.com")
        XCTAssertEqual(AddressParser.parse(AddressParser.format([a])), [a])
    }
    func testFormatQuotesNameWithComma() {
        XCTAssertEqual(AddressParser.format([EmailAddress(name: "Doe, John", email: "j@x.com")]),
                       "\"Doe, John\" <j@x.com>")
    }
    func testFormatPlainNameUnquoted() {
        XCTAssertEqual(AddressParser.format([EmailAddress(name: "Bob", email: "b@z.com")]), "Bob <b@z.com>")
    }
    func testFormatBareEmail() {
        XCTAssertEqual(AddressParser.format([EmailAddress(name: nil, email: "a@b.com")]), "a@b.com")
    }
}

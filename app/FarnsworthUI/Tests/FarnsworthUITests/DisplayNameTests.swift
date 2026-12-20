import XCTest
@testable import FarnsworthUI

final class DisplayNameTests: XCTestCase {
    func testPlainNameWithAngleAddress() {
        XCTAssertEqual(DisplayName.from("Jane Doe <jane@example.com>"), "Jane Doe")
    }
    func testQuotedNameWithCommaKeepsComma() {
        XCTAssertEqual(DisplayName.from("\"Doe, Jane\" <jane@example.com>"), "Doe, Jane")
    }
    func testBareAddressReturnsAddress() {
        XCTAssertEqual(DisplayName.from("jane@example.com"), "jane@example.com")
    }
    func testEmptyDisplayNameFallsBackToAddress() {
        XCTAssertEqual(DisplayName.from("<jane@example.com>"), "jane@example.com")
    }
    func testRFC2047QEncodedName() {
        XCTAssertEqual(DisplayName.from("=?UTF-8?Q?Jos=C3=A9?= <jose@example.com>"), "José")
    }
    func testRFC2047BEncodedName() {
        // base64 of "Jürgen" in UTF-8 is "SsO8cmdlbg=="
        XCTAssertEqual(DisplayName.from("=?UTF-8?B?SsO8cmdlbg==?= <j@example.com>"), "Jürgen")
    }
    func testMalformedHeaderDoesNotCrash() {
        XCTAssertEqual(DisplayName.from("Jane <jane@"), "Jane <jane@")
    }
    func testRFC2047ISO88591QEncodedName() {
        // 0xFC is ü in ISO-8859-1; Q-encoding =FC
        XCTAssertEqual(DisplayName.from("=?ISO-8859-1?Q?J=FCrgen?= <j@example.com>"), "Jürgen")
    }
    func testRFC2047AdjacentEncodedWordsDropWhitespace() {
        XCTAssertEqual(DisplayName.from("=?UTF-8?Q?Foo?= =?UTF-8?Q?Bar?="), "FooBar")
    }
}

/// Recipient lists and sender addresses for the conversation view (GRE-447 spec §8.3).
final class DisplayNameListTests: XCTestCase {
    func testNamesInAListRespectQuotedCommasAndFallBackToTheAddress() {
        XCTAssertEqual(DisplayName.names(inList: "\"Doe, John\" <j@x.com>, plain@y.com, Bob <b@z.com>"),
                       ["Doe, John", "plain@y.com", "Bob"])
    }

    func testNamesAreRFC2047Decoded() {
        XCTAssertEqual(DisplayName.names(inList: "=?UTF-8?Q?Ren=C3=A9e?= <r@x.com>"), ["Renée"])
    }

    /// Group syntax such as `undisclosed-recipients:;` is not a person (ruling R12). The parser has no
    /// group grammar and returns it as a bare addr-spec, which would show as a recipient named
    /// "undisclosed-recipients:;".
    func testAGroupWithNoAddressIsNotARecipient() {
        XCTAssertEqual(DisplayName.names(inList: "undisclosed-recipients:;"), [])
        XCTAssertEqual(DisplayName.names(inList: "undisclosed-recipients:;, Jane Doe <jane@example.com>"),
                       ["Jane Doe"])
    }

    func testAnEmptyHeaderHasNoNamesAndNoAddress() {
        XCTAssertEqual(DisplayName.names(inList: ""), [])
        XCTAssertEqual(DisplayName.address(""), "")
    }

    func testTheAddressIsLowercasedBecauseItSeedsTheAvatarColour() {
        XCTAssertEqual(DisplayName.address("Jane Doe <Jane@Example.COM>"), "jane@example.com")
    }
}

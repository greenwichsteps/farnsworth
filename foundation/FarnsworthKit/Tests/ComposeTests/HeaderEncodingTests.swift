import XCTest
@testable import Compose

final class HeaderEncodingTests: XCTestCase {
    func testSanitizeStripsCRLF() {
        XCTAssertEqual(HeaderEncoding.sanitize("a\r\nb"), "ab")
    }
    func testEncodedWordASCIIPassthrough() {
        XCTAssertEqual(HeaderEncoding.encodedWord("Hello"), "Hello")
    }
    func testEncodedWordNonASCIISingleWord() {
        // "Café ☕" utf-8 base64 = "Q2Fmw6kg4piV"
        XCTAssertEqual(HeaderEncoding.encodedWord("Café ☕"), "=?UTF-8?B?Q2Fmw6kg4piV?=")
    }
    func testFoldShortLineUnchanged() {
        XCTAssertEqual(HeaderEncoding.foldHeaderLine(name: "To", value: "a@b.com"), "To: a@b.com")
    }
    func testFoldLongReferencesStaysUnder998AndFoldsNear78() {
        let refs = (0..<40).map { "<msg\($0)@mail.example.com>" }.joined(separator: " ")
        let folded = HeaderEncoding.foldHeaderLine(name: "References", value: refs)
        let lines = folded.components(separatedBy: "\r\n")
        XCTAssertGreaterThan(lines.count, 1)                                   // actually folded
        for line in lines { XCTAssertLessThanOrEqual(line.utf8.count, 78) }    // per-line target
        // Continuation lines begin with a single space (folding whitespace).
        for line in lines.dropFirst() { XCTAssertTrue(line.hasPrefix(" ")) }
        // Unfolding recovers the original header.
        let unfolded = folded.replacingOccurrences(of: "\r\n ", with: " ")
        XCTAssertEqual(unfolded, "References: \(refs)")
    }
    func testFoldUnbreakableTokenLeftIntact() {
        let big = "<" + String(repeating: "x", count: 200) + "@h>"
        let folded = HeaderEncoding.foldHeaderLine(name: "In-Reply-To", value: big)
        XCTAssertEqual(folded, "In-Reply-To: \(big)")   // no interior whitespace -> not folded
    }
    func testFoldPreservesInternalDoubleSpaces() {
        let value = (0..<12).map { "token\($0)" }.joined(separator: " ") + "  a  b  end"  // double spaces
        let folded = HeaderEncoding.foldHeaderLine(name: "Subject", value: value)
        XCTAssertTrue(folded.contains("\r\n"))                              // actually folded
        // Unfolding removes only the inserted CRLF; the folding-whitespace (original space) stays.
        let unfolded = folded.replacingOccurrences(of: "\r\n", with: "")
        XCTAssertEqual(unfolded, "Subject: \(value)")                      // content preserved exactly
    }
    func testEncodedWordChunksLongNonASCII() {
        let subject = String(repeating: "café ", count: 30)   // ~180 utf-8 bytes, non-ASCII
        let out = HeaderEncoding.encodedWord(subject)
        let words = out.components(separatedBy: " ")
        XCTAssertGreaterThan(words.count, 1)                                  // actually chunked
        for w in words {
            XCTAssertTrue(w.hasPrefix("=?UTF-8?B?") && w.hasSuffix("?="))
            XCTAssertLessThanOrEqual(w.count, 75)                             // RFC 2047 limit
        }
        // Concatenating the decoded words reproduces the original (no split codepoint).
        let decoded = words.map { w -> String in
            let b64 = String(w.dropFirst("=?UTF-8?B?".count).dropLast(2))
            return String(decoding: Data(base64Encoded: b64) ?? Data(), as: UTF8.self)
        }.joined()
        XCTAssertEqual(decoded, HeaderEncoding.sanitize(subject))
    }
    func testEncodedWordChunksHeavyCombiningMarks() {
        // One grapheme cluster (base + 40 combining acute accents) = 81 UTF-8 bytes; must be
        // split across scalar-boundary words, each still <=75 chars, reassembling exactly.
        let zalgo = "e" + String(repeating: "\u{0301}", count: 40)
        let out = HeaderEncoding.encodedWord(zalgo)
        let words = out.components(separatedBy: " ")
        XCTAssertGreaterThan(words.count, 1)
        for w in words {
            XCTAssertTrue(w.hasPrefix("=?UTF-8?B?") && w.hasSuffix("?="))
            XCTAssertLessThanOrEqual(w.count, 75)
        }
        let decoded = words.map { w -> String in
            let b64 = String(w.dropFirst("=?UTF-8?B?".count).dropLast(2))
            return String(decoding: Data(base64Encoded: b64) ?? Data(), as: UTF8.self)
        }.joined()
        XCTAssertEqual(decoded, HeaderEncoding.sanitize(zalgo))
    }
    func testAddressBareUnchanged() {
        XCTAssertEqual(HeaderEncoding.encodeAddress("a@b.com"), "a@b.com")
    }
    func testAddressASCIINameUnchanged() {
        XCTAssertEqual(HeaderEncoding.encodeAddress("John Doe <j@x.com>"), "John Doe <j@x.com>")
    }
    func testAddressNonASCIINameEncodesNameOnly() {
        let out = HeaderEncoding.encodeAddress("Jörg Müller <j@x.com>")
        XCTAssertTrue(out.hasSuffix(" <j@x.com>"))            // addr-spec untouched
        let word = String(out.dropLast(" <j@x.com>".count))
        XCTAssertTrue(word.hasPrefix("=?UTF-8?B?") && word.hasSuffix("?="))
        let b64 = String(word.dropFirst("=?UTF-8?B?".count).dropLast(2))
        XCTAssertEqual(String(decoding: Data(base64Encoded: b64) ?? Data(), as: UTF8.self), "Jörg Müller")
    }
    /// Review 3-compose-send #9: a non-ASCII name that `AddressParser.format` quoted (it has a comma)
    /// is encoded WITHOUT the quote marks, so the recipient sees Müller, Hans, not "Müller, Hans".
    func testAQuotedNonASCIINameIsEncodedWithoutItsQuotes() {
        let out = HeaderEncoding.encodeAddress("\"Müller, Hans\" <h@x.de>")
        XCTAssertTrue(out.hasSuffix(" <h@x.de>"))
        let word = String(out.dropLast(" <h@x.de>".count))
        XCTAssertTrue(word.hasPrefix("=?UTF-8?B?") && word.hasSuffix("?="), out)
        let b64 = String(word.dropFirst("=?UTF-8?B?".count).dropLast(2))
        XCTAssertEqual(String(decoding: Data(base64Encoded: b64) ?? Data(), as: UTF8.self), "Müller, Hans")
        // An escaped quote inside the name comes out as the quote it stands for.
        let escaped = HeaderEncoding.encodeAddress("\"Zoë \\\"Z\\\" Ng\" <z@x.com>")
        let w2 = String(escaped.dropLast(" <z@x.com>".count).dropFirst("=?UTF-8?B?".count).dropLast(2))
        XCTAssertEqual(String(decoding: Data(base64Encoded: w2) ?? Data(), as: UTF8.self), "Zoë \"Z\" Ng")
        // An ASCII quoted name stays a quoted-string, as before.
        XCTAssertEqual(HeaderEncoding.encodeAddress("\"Doe, John\" <j@x.com>"), "\"Doe, John\" <j@x.com>")
    }
    func testAddressListJoins() {
        XCTAssertEqual(HeaderEncoding.encodeAddressList(["a@b.com", "c@d.com"]), "a@b.com, c@d.com")
    }
    func testRFC2231ASCIIStaysQuoted() {
        XCTAssertEqual(HeaderEncoding.rfc2231Param("filename", "report.pdf"), "filename=\"report.pdf\"")
    }
    func testRFC2231ASCIIStripsQuoteBreakout() {
        XCTAssertEqual(HeaderEncoding.rfc2231Param("name", "a\".pdf\"; evil=\"x"), "name=\"a.pdf; evil=x\"")
    }
    func testRFC2231NonASCIIExtended() {
        // "posé.pdf": é = U+00E9 = UTF-8 C3 A9; "." is an attribute-char (not percent-encoded).
        XCTAssertEqual(HeaderEncoding.rfc2231Param("filename", "posé.pdf"), "filename*=UTF-8''pos%C3%A9.pdf")
    }
}

import XCTest
import MailStore
@testable import FarnsworthUI

/// GRE-382: the .ics is parsed once per message and text, not on every render.
final class InviteMemoTests: XCTestCase {
    private let text = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u1\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"

    func testSameMessageAndTextParsesOnce() {
        var parses = 0
        var memo = InviteMemo { parses += 1; return ICSParser.parse($0) }
        let a = memo.invite(accountId: "a", messageId: "m", text: text)
        let b = memo.invite(accountId: "a", messageId: "m", text: text)
        XCTAssertEqual(parses, 1)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a?.uid, "u1")
    }

    func testChangedTextOrAnotherMessageOrAccountParsesAgain() {
        var parses = 0
        var memo = InviteMemo { parses += 1; return ICSParser.parse($0) }
        _ = memo.invite(accountId: "a", messageId: "m", text: text)
        _ = memo.invite(accountId: "a", messageId: "m", text: text.replacingOccurrences(of: "u1", with: "u2"))
        _ = memo.invite(accountId: "a", messageId: "n", text: text)
        _ = memo.invite(accountId: "b", messageId: "m", text: text)
        XCTAssertEqual(parses, 4)
    }

    func testNoTextParsesNothing() {
        var parses = 0
        var memo = InviteMemo { parses += 1; return ICSParser.parse($0) }
        XCTAssertNil(memo.invite(accountId: "a", messageId: "m", text: nil))
        XCTAssertEqual(parses, 0)
    }

    func testAnUnparseableTextIsRememberedToo() {
        var parses = 0
        var memo = InviteMemo { parses += 1; return ICSParser.parse($0) }
        XCTAssertNil(memo.invite(accountId: "a", messageId: "m", text: "junk"))
        XCTAssertNil(memo.invite(accountId: "a", messageId: "m", text: "junk"))
        XCTAssertEqual(parses, 1)
    }

    func testTheMemoIsBounded() {
        var memo = InviteMemo { ICSParser.parse($0) }
        for i in 0 ..< (InviteMemo.limit + 50) { _ = memo.invite(accountId: "a", messageId: "m\(i)", text: text) }
        XCTAssertLessThanOrEqual(memo.count, InviteMemo.limit)
    }
}

import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

final class LoginCodeActionsTests: XCTestCase {
    func testCopyWritesTheCodeAsPlainTextMarkedConcealed() {
        let board = NSPasteboard(name: NSPasteboard.Name("fw-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        LoginCodeActions.copy("552019", to: board)
        XCTAssertEqual(board.string(forType: .string), "552019")
        XCTAssertTrue(board.types?.contains(LoginCodeActions.concealedType) == true,
                      "clipboard managers that honour the concealed type must not record a code")
    }

    /// Open follows the email view's user-click rule, so a link a user could not open from the email
    /// cannot be opened from the bar either.
    func testOpenableIsTheEmailViewsClickRule() {
        XCTAssertEqual(LoginCodeActions.openable(URL(string: "https://example.com/login")!)?.host, "example.com")
        XCTAssertNil(LoginCodeActions.openable(URL(string: "file:///etc/passwd")!))
        XCTAssertNil(LoginCodeActions.openable(URL(string: "javascript:alert(1)")!))
    }

    /// M9: Open is for web sign-in links only, whatever the email view allows a click to do.
    func testOpenableIsWebOnly() {
        XCTAssertNil(LoginCodeActions.openable(URL(string: "mailto:security@example.com")!))
        XCTAssertNil(LoginCodeActions.openable(URL(string: "tel:+14155550147")!))
        XCTAssertNotNil(LoginCodeActions.openable(URL(string: "http://example.com/login")!))
    }

    @MainActor
    func testCopyingSaysCodeCopied() async throws {
        let c = MailboxCoordinator(store: try MailStore(), scopeDefaults: .transient())
        // A private pasteboard, so the test never overwrites the user's clipboard (M7).
        let board = NSPasteboard(name: NSPasteboard.Name("fw-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        c.loginCodePasteboard = board
        c.copyLoginCode("552019")
        XCTAssertEqual(c.statusMessage, "Code copied.")
        XCTAssertEqual(board.string(forType: .string), "552019", "the copy went to the injected pasteboard")
    }
}

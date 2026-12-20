import XCTest
@testable import FarnsworthUI

/// The link Open in Gmail, Copy Gmail Link and Send Link to all use (GRE-476).
final class GmailLinkTests: XCTestCase {
    /// `#all/`, not `#inbox/`. Most of a Gmail mailbox is archived, and an inbox-scoped link breaks
    /// the moment the conversation leaves the Inbox, which is the common case rather than the edge.
    func testTheLinkAddressesTheMessageWhereverItLives() throws {
        let url = try XCTUnwrap(GmailLink.url(messageID: "18c4f2a9b7e1"))
        XCTAssertEqual(url.absoluteString, "https://mail.google.com/mail/u/0/#all/18c4f2a9b7e1")
    }

    /// A message id is hex in practice, but the id is a server-controlled string and this builds a
    /// URL out of it. Anything outside the alphanumerics is escaped rather than concatenated.
    func testAnUnexpectedIdIsEscapedRatherThanConcatenated() throws {
        let url = try XCTUnwrap(GmailLink.url(messageID: "a b/../#x"))
        XCTAssertEqual(url.absoluteString,
                       "https://mail.google.com/mail/u/0/#all/a%20b%2F%2E%2E%2F%23x")
        XCTAssertFalse(url.absoluteString.hasSuffix("#x"), "a raw fragment reached the URL")
    }

    /// No id, no link, and the menu withholds all three entries rather than offering one that opens
    /// the mailbox root.
    func testAnEmptyIdHasNoLink() {
        XCTAssertNil(GmailLink.url(messageID: ""))
    }
}

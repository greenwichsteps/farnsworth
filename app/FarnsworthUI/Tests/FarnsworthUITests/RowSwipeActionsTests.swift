import XCTest
import MailStore
@testable import FarnsworthUI

/// Swiping a list row (founder, 2026-11-24, "swipe later" from 2026-11-02): left archives, right marks
/// read or unread, as in Apple Mail; trash and star stay on hover. A two-finger swipe on a trackpad,
/// and a finger on the touchscreen MacBook Pro if macOS routes it to the same place.
@MainActor
final class RowSwipeActionsTests: XCTestCase {
    private func row(unread: Bool = true, inbox: Bool = true, trash: Bool = false) -> MailRow {
        MailRow(id: .thread("t1"), threadID: "t1", participants: [Person(name: "Ann", address: "a@x.com")],
                subject: "S", snippet: "s", date: "May 2", isUnread: unread, isStarred: false,
                isInInbox: inbox, chips: [], messageCount: 1, isInTrash: trash)
    }
    private let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")

    func testSwipingLeftArchivesAnInboxRow() {
        XCTAssertEqual(RowSwipeActions.left(row: row(), mailbox: inbox), .archive)
    }

    /// Where Archive means nothing (Trash, Spam, mail already out of the Inbox), a left swipe offers
    /// nothing rather than something else under the same gesture. A full swipe there must never turn
    /// into Delete Forever.
    func testSwipingLeftOffersNothingWhereThereIsNothingToArchive() {
        XCTAssertNil(RowSwipeActions.left(row: row(inbox: false, trash: true), mailbox: .systemLabel(id: "TRASH", name: "Trash")))
        XCTAssertNil(RowSwipeActions.left(row: row(inbox: false), mailbox: .allMail))
    }

    func testSwipingRightMarksAnUnreadRowReadAndAReadRowUnread() {
        XCTAssertEqual(RowSwipeActions.right(row: row(unread: true), mailbox: inbox), .read(.read))
        XCTAssertEqual(RowSwipeActions.right(row: row(unread: false), mailbox: inbox), .read(.unread))
    }
}

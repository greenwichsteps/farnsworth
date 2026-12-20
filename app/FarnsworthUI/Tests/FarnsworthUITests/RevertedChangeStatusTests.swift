import XCTest
@testable import FarnsworthUI

/// The status line for a change Gmail refused for good (GRE-415).
///
/// Pure: every case here is the mapping from a queue entry to the sentence the sidebar shows, with no
/// store, no coordinator and no flush. The end-to-end wiring is in `TriageTests`.
final class RevertedChangeStatusTests: XCTestCase {
    /// Stands in for the coordinator's sidebar lookup.
    private let names: (String) -> String = { $0 == "Label_9" ? "Work" : $0 }

    private func message(_ changes: [RevertedChange]) -> String? {
        RevertedChangeStatus.message(for: changes, labelName: names)
    }
    private func labels(add: [String] = [], remove: [String] = []) -> RevertedChange {
        RevertedChange(kind: .labels, added: add, removed: remove)
    }

    /// The common case by far: a flush that rejected nothing must not replace the success line the
    /// action already showed.
    func testNothingRejectedSaysNothing() {
        XCTAssertNil(message([]))
    }

    // MARK: - each action the app offers, named the way the user pressed it

    func testArchive() {
        XCTAssertEqual(message([labels(remove: ["INBOX"])]), "Couldn't archive. Undone.")
    }

    func testTrashAndPutBack() {
        // Trash is queued as `add TRASH, remove INBOX`, so the operation is the only thing that can
        // tell these from an ordinary label change. Untrash carries the labels it is restoring.
        XCTAssertEqual(message([RevertedChange(kind: .trash, added: ["TRASH"], removed: ["INBOX"])]),
                       "Couldn't move to Trash. Undone.")
        XCTAssertEqual(message([RevertedChange(kind: .untrash, added: ["INBOX"], removed: ["TRASH"])]),
                       "Couldn't move back. Undone.")
    }

    func testStarAndUnstar() {
        XCTAssertEqual(message([labels(add: ["STARRED"])]), "Couldn't star. Undone.")
        XCTAssertEqual(message([labels(remove: ["STARRED"])]), "Couldn't unstar. Undone.")
    }

    func testMarkReadAndUnread() {
        XCTAssertEqual(message([labels(remove: ["UNREAD"])]), "Couldn't mark read. Undone.")
        XCTAssertEqual(message([labels(add: ["UNREAD"])]), "Couldn't mark unread. Undone.")
    }

    /// Report Spam and Not Spam each name a label the plainer rules would otherwise match: Report
    /// Spam removes INBOX like an archive, Not Spam adds it like a move to the Inbox.
    func testSpamAndNotSpam() {
        XCTAssertEqual(message([labels(add: ["SPAM"], remove: ["INBOX"])]),
                       "Couldn't report spam. Undone.")
        XCTAssertEqual(message([labels(add: ["INBOX"], remove: ["SPAM"])]),
                       "Couldn't move to Inbox. Undone.")
    }

    func testMoveToInbox() {
        // `moveToInbox` strips SPAM and TRASH as well, so this must not read as a move to Spam.
        XCTAssertEqual(message([labels(add: ["INBOX"], remove: ["SPAM", "TRASH"])]),
                       "Couldn't move to Inbox. Undone.")
    }

    /// The additive drag onto a label and the "Move to" that also removes the source are different
    /// actions and are named differently, matching the "Labeled Work" / "Moved to Work" pair the
    /// success line already uses.
    func testLabelledVersusMoved() {
        XCTAssertEqual(message([labels(add: ["Label_9"])]), "Couldn't label Work. Undone.")
        XCTAssertEqual(message([labels(add: ["Label_9"], remove: ["INBOX"])]),
                       "Couldn't move to Work. Undone.")
        XCTAssertEqual(message([labels(remove: ["Label_9"])]), "Couldn't remove Work. Undone.")
    }

    /// A recategorize adds one `CATEGORY_*` and removes the others, so it reads as a move to the
    /// destination rather than as a removal of four things.
    func testRecategorize() {
        XCTAssertEqual(message([labels(add: ["CATEGORY_SOCIAL"],
                                       remove: ["CATEGORY_PERSONAL", "CATEGORY_UPDATES"])]),
                       "Couldn't move to CATEGORY_SOCIAL. Undone.",
                       "the category's display name is the coordinator's job, not this one's")
    }

    /// Nothing the app queues reaches this, so it says less rather than reciting label ids.
    func testAnUnrecognisedCombinationStaysVague() {
        XCTAssertEqual(message([labels(add: ["Label_9", "Label_8"], remove: ["Label_7", "Label_6"])]),
                       "Couldn't save that change. Undone.")
    }

    // MARK: - a batch is one line

    /// One user action queues one mutation per MESSAGE, so a rejected trash on a five-message
    /// conversation arrives as five identical reports. They are one thing that failed and get one line.
    func testIdenticalRejectionsCollapseIntoOneLine() {
        let five = Array(repeating: RevertedChange(kind: .trash, added: ["TRASH"], removed: ["INBOX"]),
                         count: 5)
        XCTAssertEqual(message(five), "Couldn't move to Trash. Undone.")
    }

    /// A flush drains the whole queue, which can hold entries from more than one action. Naming the
    /// first of them would name the wrong action about as often as the right one.
    func testAMixedBatchSaysSoRatherThanPickingOne() {
        XCTAssertEqual(message([labels(remove: ["INBOX"]), labels(add: ["STARRED"])]),
                       "Couldn't save some changes. Undone.")
    }

    /// Entries collapse on the VERB, not on the labels, so two moves to the same destination made
    /// from different mailboxes read as one thing. What the user recognises is "the move failed",
    /// and which label each one was moved out of is not part of that.
    func testEntriesWithDifferentLabelsButOneVerbCollapse() {
        XCTAssertEqual(message([labels(add: ["Label_9"], remove: ["INBOX"]),
                                labels(add: ["Label_9"], remove: ["CATEGORY_UPDATES"])]),
                       "Couldn't move to Work. Undone.")
    }
}

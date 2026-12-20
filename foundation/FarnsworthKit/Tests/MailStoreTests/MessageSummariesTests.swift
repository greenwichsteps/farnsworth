import XCTest
@testable import MailStore

/// The unthreaded list queries (GRE-448 §6.2): one row per message, with every flag read from that
/// message's own labels rather than from a union over its thread.
final class MessageSummariesTests: XCTestCase {
    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    /// T1: M1 (older, unread) and M2 (newer, starred, has an attachment), both in the Inbox.
    /// T2: M3 in the Inbox and Social. T3: M4 archived with no date, M5 in Trash. T4: M6 in Spam.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "UNREAD", "STARRED", "TRASH", "SPAM", "CATEGORY_PERSONAL",
                                  "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"]
            .map { Label(id: $0, name: $0, type: "system") })
        try await s.upsertThreads([Thread(id: "T1"), Thread(id: "T2"), Thread(id: "T3"), Thread(id: "T4")])
        try await s.upsertMessages([
            Message(id: "M1", threadId: "T1", sender: "a@x.com", subject: "Lunch", snippet: "one",
                    internalDate: date(100)),
            Message(id: "M2", threadId: "T1", sender: "b@x.com", subject: "Re: Lunch", snippet: "two",
                    internalDate: date(200), hasAttachments: true),
            Message(id: "M3", threadId: "T2", sender: "c@x.com", subject: "Party", snippet: "three",
                    internalDate: date(300)),
            Message(id: "M4", threadId: "T3", sender: "d@x.com", subject: "Old", snippet: "four",
                    internalDate: nil),
            Message(id: "M5", threadId: "T3", sender: "e@x.com", subject: "Junk", snippet: "five",
                    internalDate: date(400)),
            Message(id: "M6", threadId: "T4", sender: "f@x.com", subject: "Spam", snippet: "six",
                    internalDate: date(500)),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "M1", labelId: "INBOX"), MessageLabel(messageId: "M1", labelId: "UNREAD"),
            MessageLabel(messageId: "M2", labelId: "INBOX"), MessageLabel(messageId: "M2", labelId: "STARRED"),
            MessageLabel(messageId: "M3", labelId: "INBOX"),
            MessageLabel(messageId: "M3", labelId: "CATEGORY_SOCIAL"),
            MessageLabel(messageId: "M5", labelId: "TRASH"),
            MessageLabel(messageId: "M6", labelId: "SPAM"),
        ])
        return s
    }

    func testInLabelListsEveryMessageCarryingTheLabelNewestFirst() async throws {
        // Fails if the query collapses to threads: T1 would then be one row, not M2 and M1.
        let s = try await store()

        let rows = try await s.messageSummaries(inLabel: "INBOX", accounts: [Account.migratedID])

        XCTAssertEqual(rows.map(\.id), ["M3", "M2", "M1"])
    }

    func testFlagsAndFieldsDescribeTheOneMessage() async throws {
        // Fails if labels are read per thread: M2's STARRED would appear on M1 as well.
        let s = try await store()

        let rows = try await s.messageSummaries(inLabel: "INBOX", accounts: [Account.migratedID])

        let m1 = try XCTUnwrap(rows.first { $0.id == "M1" })
        let m2 = try XCTUnwrap(rows.first { $0.id == "M2" })
        XCTAssertEqual(m1.labelIds, ["INBOX", "UNREAD"], "M2's star must not reach its sibling")
        XCTAssertEqual(m2.labelIds, ["INBOX", "STARRED"], "M1's unread must not reach its sibling")
        XCTAssertFalse(m1.hasAttachments)
        XCTAssertTrue(m2.hasAttachments)
        XCTAssertEqual(m1.threadId, "T1")
        XCTAssertEqual(m1.subject, "Lunch")
        XCTAssertEqual(m1.sender, "a@x.com")
        XCTAssertEqual(m1.snippet, "one")
        XCTAssertEqual(m1.date, date(100))
    }

    func testAllMailExcludesTrashAndSpamAndPutsUndatedMessagesLast() async throws {
        // Fails if the filter checks the thread instead of the message, or if the order is ASC (M4 first).
        let s = try await store()

        let rows = try await s.messageSummariesAllMail(accounts: [Account.migratedID])

        XCTAssertEqual(rows.map(\.id), ["M3", "M2", "M1", "M4"], "M5 is in Trash, M6 in Spam, M4 has no date")
    }

    func testEqualDatesBreakTiesByIDDescending() async throws {
        // Descending, not ascending as the threaded lists do: it is the only direction the
        // (internalDate, id) index can deliver without a sort (see `MailStore.messageRowsSQL`).
        let s = try await store()
        try await s.upsertMessages([Message(id: "M7", threadId: "T2", sender: "g@x.com", subject: "Party",
                                            internalDate: date(300))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M7", labelId: "INBOX")])

        let rows = try await s.messageSummaries(inLabel: "INBOX", accounts: [Account.migratedID])

        XCTAssertEqual(rows.map(\.id), ["M7", "M3", "M2", "M1"])
    }

    func testACategoryIsTheInboxIntersectedWithThatCategory() async throws {
        // Fails if the Inbox half of the filter is dropped: M8 would be listed.
        let s = try await store()
        try await s.upsertMessages([Message(id: "M8", threadId: "T4", subject: "Not in inbox",
                                            internalDate: date(600))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M8", labelId: "CATEGORY_SOCIAL")])

        let rows = try await s.messageSummaries(inCategory: .social, accounts: [Account.migratedID])

        XCTAssertEqual(rows.map(\.id), ["M3"], "M8 is Social but not in the Inbox")
    }

    func testPrimaryIsInboxMessagesWithNoOtherCategory() async throws {
        // Fails if Primary requires CATEGORY_PERSONAL (M1 and M2 would vanish) or omits one exclusion.
        let s = try await store()
        try await s.upsertMessages([
            Message(id: "M9", threadId: "T2", subject: "Personal", internalDate: date(50)),
            Message(id: "M10", threadId: "T2", subject: "Promo", internalDate: date(60)),
            Message(id: "M11", threadId: "T2", subject: "Update", internalDate: date(70)),
            Message(id: "M12", threadId: "T2", subject: "Forum", internalDate: date(80)),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "M9", labelId: "INBOX"), MessageLabel(messageId: "M9", labelId: "CATEGORY_PERSONAL"),
            MessageLabel(messageId: "M10", labelId: "INBOX"), MessageLabel(messageId: "M10", labelId: "CATEGORY_PROMOTIONS"),
            MessageLabel(messageId: "M11", labelId: "INBOX"), MessageLabel(messageId: "M11", labelId: "CATEGORY_UPDATES"),
            MessageLabel(messageId: "M12", labelId: "INBOX"), MessageLabel(messageId: "M12", labelId: "CATEGORY_FORUMS"),
        ])

        let rows = try await s.messageSummaries(inCategory: .primary, accounts: [Account.migratedID])

        XCTAssertEqual(rows.map(\.id), ["M2", "M1", "M9"],
                       "uncategorized and Personal Inbox mail only; M3 is Social, M10-M12 are other tabs")
    }

    /// Converted from the deleted ids-based `messageSummaries(ids:accounts:)` (GRE-205 Task 8: it had
    /// no production caller once `LiveSearch` and `MailListModel.searchRows` moved onto `MessageRef`
    /// pairs) to the pair-based `refs:` form. Ordering, skipping an unknown id, and empty input are not
    /// specific to the ids-based spelling, so the behavior pinned here is unchanged.
    func testIDsReturnsTheExistingIDsNewestFirst() async throws {
        // Fails if results keep the input order or an unknown id throws.
        let s = try await store()
        let refs = ["M1", "not-in-store", "M3"].map { MessageRef(accountId: Account.migratedID, id: $0) }

        let rows = try await s.messageSummaries(refs: refs, accounts: [Account.migratedID])

        XCTAssertEqual(rows.map(\.id), ["M3", "M1"])
    }

    func testEmptyIDsReturnsEmpty() async throws {
        // Pins empty in, empty out. It cannot tell whether the guard exists.
        let s = try await store()

        let rows = try await s.messageSummaries(refs: [], accounts: [Account.migratedID])

        XCTAssertTrue(rows.isEmpty)
    }
}

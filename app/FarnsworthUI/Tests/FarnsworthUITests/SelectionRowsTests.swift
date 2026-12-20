import XCTest
@testable import FarnsworthUI
import MailStore

/// `MailboxCoordinator.selectionRows` (perf P7): the rows behind the selection, in LIST order, looked
/// up by id instead of scanning every loaded row. Two accounts hold the SAME thread ids with
/// different dates, so a lookup that ignored the account would return the wrong account's row, and the
/// list spans two pages, so a lookup against a stale index would miss rows the second page added.
@MainActor
final class SelectionRowsTests: XCTestCase {
    private let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")
    private static let a = Account.migratedID
    private static let b = "second"

    /// `n` threads `t1...tn` in each account (message `m<i>`), A's dated `i * 2`, B's `i * 2 + 1`, so
    /// the two interleave and every thread id exists in both accounts.
    private func store(threads n: Int) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Self.a, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: Self.b, email: "b@example.com", sortIndex: 1))
        for (acct, offset) in [(Self.a, 0), (Self.b, 1)] {
            try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: acct),
                                      Label(id: "UNREAD", name: "UNREAD", type: "system", accountId: acct)])
            try await s.upsertThreads((1...n).map { Thread(id: "t\($0)", accountId: acct) })
            try await s.upsertMessages((1...n).map {
                Message(id: "m\($0)", threadId: "t\($0)", sender: "x@y.com", subject: "S\($0)",
                        internalDate: Date(timeIntervalSince1970: TimeInterval($0 * 2 + offset)), accountId: acct)
            })
            try await s.upsertMessageLabels((1...n).map { MessageLabel(messageId: "m\($0)", labelId: "INBOX", accountId: acct) })
        }
        return s
    }

    private func pagedCoordinator() async throws -> MailboxCoordinator {
        // 2 accounts x 200 threads = 400 rows: one page is 300, so a second page is needed.
        let c = MailboxCoordinator(store: try await store(threads: 200), scopeDefaults: .transient())
        await c.start()
        await c.select(item: inbox)
        XCTAssertEqual(c.scopedAccounts, [Self.a, Self.b], "fixture premise: both accounts in scope")
        c.listScrolled()
        await c.loadMore()
        XCTAssertEqual(c.list.rows.count, 400, "fixture premise: the list spans two pages")
        return c
    }

    func testSelectionRowsAreTheSelectedRowsInListOrderAcrossPagesAndAccounts() async throws {
        let c = try await pagedCoordinator()
        let rows = c.list.rows
        XCTAssertEqual(Set(rows.map(\.accountId)), [Self.a, Self.b])
        // Spread over the first page, the second page, both accounts, picked out of list order.
        let picked = [390, 3, 150, 299, 300, 251, 4, 399].map { rows[$0] }
        c.selectFromList(Set(picked.map(\.id)))

        let expected = rows.filter { c.selectedTargets.contains($0.id) }
        XCTAssertEqual(expected.count, picked.count)
        XCTAssertEqual(c.selectionRows.map(\.id), expected.map(\.id), "same rows, in list order")
        XCTAssertEqual(c.selectionRows, expected, "and the very rows the list holds")
        XCTAssertEqual(c.selectionRows.map(\.id), c.orderedSelection)
    }

    func testTheSameThreadIdInTheOtherAccountIsNotTheSelectedRow() async throws {
        let c = try await pagedCoordinator()
        let row = c.list.rows[10]
        let twin = c.list.rows.first { $0.threadID == row.threadID && $0.accountId != row.accountId }
        XCTAssertNotNil(twin, "fixture premise: the thread id exists in both accounts")
        c.selectFromList([row.id])
        XCTAssertEqual(c.selectionRows.map(\.id), [row.id])
        XCTAssertEqual(MailboxActionAvailability(c).row?.accountId, row.accountId)
    }

    func testARowThatLeftTheListAfterAReloadIsNoLongerASelectionRow() async throws {
        let c = try await pagedCoordinator()
        let rows = c.list.rows
        let keep = rows[5], leave = rows[6]
        c.selectFromList([keep.id, leave.id])
        XCTAssertEqual(c.selectionRows.count, 2)

        // Take `leave` out of the Inbox through the store, then reload the list the way a sync does.
        _ = try await c.store.applyLabelChange(threadID: leave.threadID, accountId: leave.accountId,
                                               add: [], remove: ["INBOX"])
        await c.syncNow(reconcilingLabels: false)

        XCTAssertNil(c.list.rows.first { $0.id == leave.id }, "fixture premise: the row left the list")
        XCTAssertNil(c.list.rowsByID[leave.id], "the index must not serve a row that left")
        XCTAssertFalse(c.selectionRows.contains { $0.id == leave.id })
        XCTAssertEqual(c.selectionRows.map(\.id), c.list.rows.filter { c.selectedTargets.contains($0.id) }.map(\.id))
    }
}

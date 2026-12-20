import XCTest
@testable import MailStore

final class BackfillStateTests: XCTestCase {
    private func twoAccounts() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        return s
    }

    /// The cursor write every delta makes must not touch the backfill stamp. A whole-row upsert did,
    /// which would have reset it to nil on every 15s tick and re-listed a 134k mailbox forever.
    func testWritingTheCursorKeepsTheBackfillStamp() async throws {
        let s = try await twoAccounts()
        try await s.setHistoryId("10", accountId: "second")
        let stamp = Date(timeIntervalSince1970: 1_000_000)
        try await s.setBackfillCompleted(accountId: "second", at: stamp)
        try await s.setHistoryId("11", accountId: "second")
        let state = try await s.syncState(accountId: "second")
        XCTAssertEqual(state?.historyId, "11")
        XCTAssertEqual(state?.backfillCompletedAt, stamp)
    }

    func testOnlyAccountsWithACursorAndNoStampNeedBackfill() async throws {
        let s = try await twoAccounts()
        try await s.setHistoryId("5", accountId: Account.migratedID)
        try await s.setHistoryId("9", accountId: "second")
        try await s.setBackfillCompleted(accountId: Account.migratedID, at: Date())
        let pending = try await s.accountsNeedingBackfill()
        XCTAssertEqual(pending, ["second"])
    }

    /// No cursor means Phase 1 has not run; backfilling it would enumerate a mailbox the delta cannot
    /// yet follow.
    func testAnAccountWithNoCursorDoesNotNeedBackfillYet() async throws {
        let s = try await twoAccounts()
        let pending = try await s.accountsNeedingBackfill()
        XCTAssertEqual(pending, [])
    }

    func testClearingTheStampPutsTheAccountBackInTheQueue() async throws {
        let s = try await twoAccounts()
        try await s.setHistoryId("9", accountId: "second")
        try await s.setBackfillCompleted(accountId: "second", at: Date())
        try await s.setBackfillCompleted(accountId: "second", at: nil)
        let pending = try await s.accountsNeedingBackfill()
        XCTAssertEqual(pending, ["second"])
    }

    /// FR-I2. A reopen at or after a pass's start blocks that pass's stamp; one before it does not.
    /// Both cases sit inside ONE millisecond, which is GRDB's own date precision: bound at that
    /// precision the earlier reopen would tie with the pass start and wrongly block the stamp, which
    /// is what an ordinary Phase 1 followed straight away by a pass would hit.
    func testAReopenBlocksTheStampOnlyWhenItIsNotBeforeThePassStart() async throws {
        let s = try await twoAccounts()
        try await s.setHistoryId("5", accountId: Account.migratedID)
        try await s.setHistoryId("9", accountId: "second")
        let base = Date(timeIntervalSince1970: 1_700_000_000.123_1)
        let passStart = base.addingTimeInterval(0.000_2)

        try await s.reopenBackfill(accountId: "second", at: base)
        let stampedAfterEarlierReopen = try await s.stampBackfillCompleted(accountId: "second", passStartedAt: passStart)
        XCTAssertTrue(stampedAfterEarlierReopen, "a reopen 100 microseconds before the pass started must not block it")

        try await s.reopenBackfill(accountId: "second", at: base.addingTimeInterval(0.000_3))
        let reopened = try await s.syncState(accountId: "second")
        XCTAssertNil(reopened?.backfillCompletedAt, "a reopen clears the stamp")
        XCTAssertNotNil(reopened?.backfillReopenedAt)
        let stampedAfterLaterReopen = try await s.stampBackfillCompleted(accountId: "second", passStartedAt: passStart)
        XCTAssertFalse(stampedAfterLaterReopen, "a reopen after the pass started must block it")
        let pending = try await s.accountsNeedingBackfill()
        XCTAssertTrue(pending.contains("second"))
        let primary = try await s.syncState(accountId: Account.migratedID)
        XCTAssertNil(primary?.backfillReopenedAt, "a reopen is scoped to its account")
    }
}

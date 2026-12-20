import XCTest
@testable import GmailSync
import GmailAPI
import MailStore

/// One engine per account, over a shared store (GRE-205).
///
/// Every test here uses TWO accounts, because that is the only configuration in which any of these
/// defects is reachable — and it is why none of them was visible before. The engine used to be
/// account-blind: it read the whole store and compared it against one Gmail account's answer.
final class PerAccountSyncTests: XCTestCase {
    /// Two accounts, each with an Inbox, and a user label belonging to the FIRST one.
    private func twoAccountStore() async throws -> MailStore {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        for account in [Account.migratedID, "second"] {
            try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system", accountId: account)])
        }
        try await store.upsertLabels([Label(id: "Label_9", name: "Mercury", type: "user",
                                            accountId: Account.migratedID)])
        return store
    }

    private func api(labels: [GmailLabel]) -> FakeGmailAPI {
        let a = FakeGmailAPI(); a.labels = labels; return a
    }

    /// The additive half stays in its own lane: syncing one account must not invent or remove
    /// labels in another.
    ///
    /// **This test does NOT catch an unscoped `allLabels()`, despite what its first comment claimed,
    /// and the correction is the useful part.** Measured: reverting the read to `allLabels()` leaves
    /// this passing, because the DELETE is separately scoped so the other account's label survives
    /// anyway. What an unscoped read actually breaks is the destructive half going dead for account
    /// two — caught by `testALabelTheAccountReallyLostIsStillDeleted` below — and the colour-refresh
    /// branch reading another account's row. A comment that names the wrong guard is worse than
    /// none: it is what a future reader trusts when deciding the destructive path is safe.
    func testSyncingOneAccountDoesNotDeleteAnotherAccountsLabels() async throws {
        let store = try await twoAccountStore()
        // The second account's Gmail has no Mercury — it is the first account's label.
        let engine = SyncEngine(api: api(labels: [GmailLabel(id: "INBOX", name: "Inbox", type: "system")]),
                                store: store, accountId: "second")

        try await engine.reconcileLabels()

        let firstAccountLabels = try await store.labelIDs(accountId: Account.migratedID)
        XCTAssertTrue(firstAccountLabels.contains("Label_9"),
                      "syncing the second account deleted the first account's user label")
        let secondAccountLabels = try await store.labelIDs(accountId: "second")
        XCTAssertFalse(secondAccountLabels.contains("Label_9"),
                       "the label leaked into the account that does not have it")
    }

    /// A label Gmail really did drop is still deleted — the fix must not simply disable the
    /// destructive half, which would pass the test above for the wrong reason.
    ///
    /// **Uses the SECOND account deliberately, and the first version of this did not.** Written
    /// against the migrated account it proved nothing: every scoped read here DEFAULTS to that
    /// account, so removing the scoping changed no behaviour and the mutation survived. A test whose
    /// fixture matches the default cannot see the parameter at all. The real consequence of an
    /// unscoped read is precisely this: the delete half silently stops working for account two, and
    /// the GRE-485 defect returns for every account but the first.
    func testALabelTheAccountReallyLostIsStillDeleted() async throws {
        let store = try await twoAccountStore()
        try await store.upsertLabels([Label(id: "Label_7", name: "Gone", type: "user", accountId: "second")])
        let engine = SyncEngine(api: api(labels: [GmailLabel(id: "INBOX", name: "Inbox", type: "system")]),
                                store: store, accountId: "second")

        try await engine.reconcileLabels()

        let secondIDs = try await store.labelIDs(accountId: "second")
        XCTAssertFalse(secondIDs.contains("Label_7"),
                       "a label the SECOND account lost was kept, so the destructive half is dead for it")
    }

    /// `reconcileLabels`'s EXISTING-label branch rebuilds a `Label` from `refreshed` to keep the
    /// stored colour, and that rebuild used to omit `accountId`, silently taking `Label.init`'s
    /// default (`Account.migratedID`), caught only by `owned(updated)` wrapping the whole batch
    /// before the store write (GRE-511 fix round 1).
    ///
    /// Both accounts are given a label under the SAME id ("Label_9") ON PURPOSE: if the account is
    /// ever wrong here, the second account's rename does not just fail loudly, it silently UPSERTS
    /// onto the FIRST account's own "Label_9" row (same composite primary key) and renames "Mercury"
    /// to whatever Gmail called the second account's label: GRE-485's "confidently wrong data" shape,
    /// one account over. That is why this asserts BOTH sides: the second account's own label refreshed
    /// AND the first account's is untouched, not just one or the other.
    func testReconcilingAnExistingLabelStaysUnderItsOwnAccountAndNeverLeaksIntoTheMigratedOnes() async throws {
        let store = try await twoAccountStore()
        // The second account's OWN "Label_9", distinct from the first account's "Mercury" above.
        try await store.upsertLabels([Label(id: "Label_9", name: "Old Name", type: "user", accountId: "second")])
        // Gmail renamed the second account's copy. This id is already known locally for "second", so
        // `reconcileLabels` takes the EXISTING-label rebuild branch, not the new-label branch.
        let engine = SyncEngine(api: api(labels: [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                                                  GmailLabel(id: "Label_9", name: "New Name", type: "user")]),
                                store: store, accountId: "second")

        try await engine.reconcileLabels()

        let second = try await store.allLabels(accounts: ["second"]).first { $0.id == "Label_9" }
        XCTAssertEqual(second?.name, "New Name", "the second account's own label did not refresh")
        let migrated = try await store.allLabels(accounts: [Account.migratedID]).first { $0.id == "Label_9" }
        XCTAssertEqual(migrated?.name, "Mercury",
                       "the second account's rebuild silently overwrote the first account's own label")
    }

    /// Everything a sync writes has to be filed under the account that synced it, or the second
    /// account's mail lands in the first account's mailboxes.
    ///
    /// The label half pins `MailStore.replaceLabels`' choice of account: it links under its OWN
    /// `accountId` parameter (the account actually syncing), not `a.accountId` on each `MessageLabel`.
    /// `MessageMapper.message(_:accountId:)` DOES now stamp that same account onto every label it builds
    /// (fix round 1 on GRE-205 Task 8, `MessageMapperTests.testMapStampsTheGivenAccountOnTheMessageThreadAndEveryLabel`
    /// pins that directly), so the two would agree either way today -- but `replaceLabels` still must
    /// not be the one trusting `a.accountId` for this write, because a mapper is not the only source of
    /// a `MessageLabel` (`Composer.placeLocally`, `MutationFlusher`'s revert, and any future caller can
    /// build one by hand), and `replaceLabels` is the AUTHORITATIVE, most destructive write in the
    /// store. If it trusted the field instead, a SECOND account's ingest would try to link its
    /// message's INBOX label under the FIRST account, find no such message there, and silently write
    /// nothing (GRE-205 Task 2 fix round 1).
    func testIngestedMailIsFiledUnderTheAccountThatSyncedIt() async throws {
        let store = try await twoAccountStore()
        let api = self.api(labels: [GmailLabel(id: "INBOX", name: "Inbox", type: "system")])
        api.messages = [GmailMessageMeta(id: "m-b", threadId: "t-b", labelIds: ["INBOX"])]
        let engine = SyncEngine(api: api, store: store, accountId: "second")

        try await engine.fullSync()

        // Asserted through the account-scoped accessors rather than raw SQL: a row readable under
        // "second" and NOT under the migrated account is exactly the ownership claim being made.
        let underSecond = try await store.message(id: "m-b", accountId: "second")
        XCTAssertEqual(underSecond?.accountId, "second",
                       "the second account's mail was not filed under it")
        let underFirst = try await store.message(id: "m-b", accountId: Account.migratedID)
        XCTAssertNil(underFirst, "the second account's mail was filed under the first")
        // The thread came across with it, which is what makes the message reachable from a mailbox.
        let inThread = try await store.messages(inThread: "t-b", accountId: "second")
        XCTAssertEqual(inThread.map(\.id), ["m-b"])
        let underFirstThread = try await store.messages(inThread: "t-b", accountId: Account.migratedID)
        XCTAssertTrue(underFirstThread.isEmpty)
        // Its INBOX label association must land under "second" too, not get lost chasing the
        // migrated account `a.accountId` would name instead.
        let secondLabels = try await store.labelIDs(forMessage: "m-b", accountId: "second")
        XCTAssertTrue(secondLabels.contains("INBOX"),
                      "the second account's message lost its INBOX label on ingest")
    }

    /// **The one that loses mail.** `incrementalDelta` turns a `messagesDeleted` history record into
    /// `store.deleteMessages(ids:)`, and message ids now collide across accounts by design. Unscoped,
    /// a deletion in the SECOND account's Gmail deletes the FIRST account's message of the same id —
    /// silently, with no error anywhere, and unrecoverable short of a full resync.
    ///
    /// Nothing exercised `incrementalDelta` against a second account before this, so every scoped
    /// read on that path survived reverting to its `Account.migratedID` default.
    func testADeletionInOneAccountDoesNotDeleteAnotherAccountsMailOfTheSameID() async throws {
        let store = try await twoAccountStore()
        // Both accounts hold a message with the SAME Gmail id, which the composite key now permits.
        for account in [Account.migratedID, "second"] {
            try await store.upsertThreads([Thread(id: "t1", accountId: account)])
            try await store.upsertMessages([Message(id: "shared", threadId: "t1", accountId: account)])
            try await store.setSyncState(SyncState(historyId: "10", accountId: account))
        }

        // The second account's Gmail says that message is gone.
        let api = self.api(labels: [GmailLabel(id: "INBOX", name: "Inbox", type: "system")])
        api.historyRecords = [GmailHistoryRecord(messagesDeleted: [.init(message: .init(id: "shared"))])]
        try await SyncEngine(api: api, store: store, accountId: "second").incrementalDelta()

        let survivor = try await store.message(id: "shared", accountId: Account.migratedID)
        XCTAssertNotNil(survivor, "the second account's delta deleted the FIRST account's mail")
        let deleted = try await store.message(id: "shared", accountId: "second")
        XCTAssertNil(deleted, "the account that really lost the message still has it")
    }

    /// The same path's authoritative label write. `ingest` replaces each message's label set with the
    /// server's, so unscoped it would strip the other account's message of every mailbox it is in and
    /// give it nothing back — GRE-290's shape, one account over.
    func testADeltaIngestOnlyRewritesItsOwnAccountsLabels() async throws {
        let store = try await twoAccountStore()
        for account in [Account.migratedID, "second"] {
            try await store.upsertThreads([Thread(id: "t1", accountId: account)])
            try await store.upsertMessages([Message(id: "shared", threadId: "t1", accountId: account)])
            try await store.setSyncState(SyncState(historyId: "10", accountId: account))
        }
        // The migrated account's own copy, named explicitly (GRE-205 Task 8: `applyLabelChange`'s
        // bare, guessing form is gone). Naming it is also the point: the assertion below can then
        // check that EXACT account's label rather than "somewhere among all of them".
        _ = try await store.applyLabelChange(messageID: "shared", accountId: Account.migratedID,
                                             add: ["INBOX"], remove: [])

        let api = self.api(labels: [GmailLabel(id: "INBOX", name: "Inbox", type: "system")])
        api.messages = [GmailMessageMeta(id: "shared", threadId: "t1", labelIds: [])]
        api.historyRecords = [GmailHistoryRecord(labelsRemoved: [.init(message: .init(id: "shared"))])]
        try await SyncEngine(api: api, store: store, accountId: "second").incrementalDelta()

        // The migrated account's link `applyLabelChange` wrote above must survive: if the second
        // account's authoritative write reached across, it would be gone.
        let remaining = try await store.labelIDs(forMessage: "shared", accountId: Account.migratedID)
        XCTAssertTrue(remaining.contains("INBOX"),
                      "one account's delta stripped the other account's label")
    }

    /// Each engine keeps its own Gmail cursor. Sharing one means every delta runs against the other
    /// account's position, which `history.list` answers with a 404 and this codebase reads as
    /// "resync everything" — so the two accounts would permanently full-resync each other.
    func testEachEngineAdvancesOnlyItsOwnCursor() async throws {
        let store = try await twoAccountStore()
        let first = FakeGmailAPI(); first.historyId = "111"
        let second = FakeGmailAPI(); second.historyId = "222"

        try await SyncEngine(api: first, store: store, accountId: Account.migratedID).fullSync()
        try await SyncEngine(api: second, store: store, accountId: "second").fullSync()

        let a = try await store.syncState(accountId: Account.migratedID)?.historyId
        let b = try await store.syncState(accountId: "second")?.historyId
        XCTAssertEqual(a, "111")
        XCTAssertEqual(b, "222", "one account's sync moved the other account's cursor")
    }

    /// `verify` compares the store against the server. Unqualified it counts every account's mail as
    /// "extra" relative to one account's mailbox, reporting a reconciliation failure that is not one.
    func testVerifyOnlyCountsItsOwnAccountsMail() async throws {
        let store = try await twoAccountStore()
        let a = FakeGmailAPI(); a.messages = [GmailMessageMeta(id: "m-a", threadId: "t-a", labelIds: ["INBOX"])]
        let b = FakeGmailAPI(); b.messages = [GmailMessageMeta(id: "m-b", threadId: "t-b", labelIds: ["INBOX"])]
        try await SyncEngine(api: a, store: store, accountId: Account.migratedID).fullSync()
        try await SyncEngine(api: b, store: store, accountId: "second").fullSync()

        // The SECOND account's engine, for the same reason as above: `allMessageIDs()` defaults to
        // the migrated account, so verifying THAT account cannot distinguish scoped from unscoped.
        let result = try await SyncEngine(api: b, store: store, accountId: "second").verify()
        XCTAssertEqual(result.missing, 0, "its own mail was reported missing")
        XCTAssertEqual(result.extra, 0, "the other account's mail was counted as extra")
    }
}

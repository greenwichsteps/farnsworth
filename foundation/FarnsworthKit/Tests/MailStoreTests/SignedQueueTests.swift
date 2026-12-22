import XCTest
import GRDB
import CryptoKit
import Synchronization
@testable import MailStore

/// One install's keychain for tests: the key and the ledger (counting saves, able to fail).
final class TestKeychain: @unchecked Sendable {
    let key = SymmetricKey(size: .bits256)
    let ledger = CountingLedger()

    func protection(_ mode: QueueProtectionMode = .protected) -> QueueProtection {
        QueueProtection(key: key, ledger: ledger, mode: mode)
    }
}

final class CountingLedger: QueueLedgerStore, @unchecked Sendable {
    private struct S {
        var rows: [String: QueueLedgerRow]?; var generation = 0
        var saves = 0; var failSaves = false; var unreadable = false
    }
    private let s = Mutex(S())
    var saves: Int { s.withLock { $0.saves } }
    var failSaves: Bool {
        get { s.withLock { $0.failSaves } }
        set { s.withLock { $0.failSaves = newValue } }
    }
    var unreadable: Bool {
        get { s.withLock { $0.unreadable } }
        set { s.withLock { $0.unreadable = newValue } }
    }
    var stored: [String: QueueLedgerRow] { s.withLock { $0.rows ?? [:] } }
    var generation: Int { s.withLock { $0.generation } }
    func load() -> QueueLedgerLoad {
        s.withLock { s in s.unreadable ? .unavailable : (s.rows.map { .rows($0, generation: s.generation) } ?? .absent) }
    }
    func save(_ rows: [String: QueueLedgerRow], generation: Int) -> Bool {
        s.withLock { s in
            s.saves += 1
            guard !s.failSaves, !s.unreadable else { return false }
            s.rows = rows; s.generation = generation
            return true
        }
    }
}

/// Security review 2026-12-18 #7.4: queued sends and changes must prove Farnsworth wrote them, and
/// must not be usable twice.
final class SignedQueueTests: XCTestCase {
    /// One install's keychain: the same key and ledger across launches.
    private let keychain = TestKeychain()

    private func launch(_ q: DatabaseQueue) throws -> MailStore {
        try MailStore(q, queue: keychain.protection())
    }

    private func seed(_ s: MailStore) async throws {
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX")])
    }

    private func outbox(id: String, draftId: String, sendAfter: Date? = nil) -> OutboxEntry {
        OutboxEntry(id: id, draftId: draftId, threadId: nil, toSummary: "a", subject: "s", status: "queued",
                    attempts: 0, lastError: nil, createdAt: Date(), sendAfter: sendAfter)
    }

    private func injectOutbox(_ q: DatabaseQueue, id: String = "evil") async throws {
        try await q.write { db in
            try db.execute(sql: """
                INSERT INTO send_outbox (id, accountId, draftId, toSummary, subject, status, attempts, createdAt)
                VALUES (?, ?, 'victim', 'x', 'x', 'queued', 0, ?)
                """, arguments: [id, Account.migratedID, Date()])
        }
    }

    func testRowsTheAppWritesCarryAMacAndAreReturned() async throws {
        let s = try launch(DatabaseQueue())
        try await seed(s)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        let o = try await s.outboxEntries()
        let p = try await s.pendingMutations()
        XCTAssertEqual(o.map(\.id), ["o1"])
        XCTAssertNotNil(o.first?.mac)
        XCTAssertEqual(p.map(\.operation), ["trash"])
        XCTAssertNotNil(p.first?.mac)
    }

    func testQueuedRowsSurviveARelaunch() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1", sendAfter: Date().addingTimeInterval(10)))
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        let next = try launch(q)
        let o = try await next.outboxEntries()
        let p = try await next.pendingMutations()
        XCTAssertEqual(o.map(\.id), ["o1"])
        XCTAssertEqual(p.count, 1)
    }

    func testARowSignedUnderAnotherKeyIsRefused() async throws {
        let q = try DatabaseQueue()
        let other = try MailStore(q, queue: .ephemeral())
        try await other.insertOutbox(outbox(id: "o1", draftId: "d1"))
        let s = try launch(q)
        let o = try await s.outboxEntries()
        XCTAssertTrue(o.isEmpty)
    }

    func testAMacCopiedFromAnotherRowIsRefused() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await q.write { db in
            try db.execute(sql: """
                INSERT INTO send_outbox (id, accountId, draftId, toSummary, subject, status, attempts, createdAt, mac)
                SELECT 'o2', accountId, 'victim', toSummary, subject, status, attempts, createdAt, mac FROM send_outbox
                """)
        }
        let o = try await s.outboxEntries()
        XCTAssertEqual(o.map(\.id), ["o1"])
    }

    /// The Undo hold is signed: a program cannot clear it to send before the user could undo.
    func testAnEditedHoldIsRefused() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1", sendAfter: Date().addingTimeInterval(10)))
        try await q.write { db in try db.execute(sql: "UPDATE send_outbox SET sendAfter = NULL") }
        let o = try await s.outboxEntries()
        XCTAssertTrue(o.isEmpty)
    }

    func testClearingTheHoldReSigns() async throws {
        let s = try launch(DatabaseQueue())
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1", sendAfter: Date().addingTimeInterval(10)))
        try await s.clearOutboxHold(id: "o1")
        let o = try await s.outboxEntries()
        XCTAssertEqual(o.map(\.id), ["o1"])
        XCTAssertNil(o.first?.sendAfter)
    }

    /// Changed 2026-12-20 (fail visible): a refused row is no longer deleted; it waits in the Outbox
    /// for the user's OK, so it counts.
    func testTheOutboxCountIncludesARowThatNeedsYourOK() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await injectOutbox(q)
        let n = try await s.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(n, 1)
    }

    func testChangingTheDraftIdReSigns() async throws {
        let s = try launch(DatabaseQueue())
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await s.setOutboxDraftId(id: "o1", draftId: "d2")
        let o = try await s.outboxEntries()
        XCTAssertEqual(o.map(\.draftId), ["d2"])
    }

    /// With no durable key (the keychain could not give one), a row that fails is skipped but KEPT,
    /// so a later launch that can read the real key still sends it.
    func testWithATemporaryKeyARefusedRowIsKept() async throws {
        let q = try DatabaseQueue()
        let real = try launch(q)
        try await real.insertOutbox(outbox(id: "o1", draftId: "d1"))
        let temp = try MailStore(q, queue: .ephemeral(mode: .temporary))
        let seen = try await temp.outboxEntries()
        XCTAssertTrue(seen.isEmpty)
        let again = try launch(q)
        let kept = try await again.outboxEntries()
        XCTAssertEqual(kept.map(\.id), ["o1"])
    }

    // MARK: Replay (review of signed-queue, hole 3)

    /// Undo keeps the Gmail draft. A copy of the row saved before the Undo and put back after it
    /// must not send the message the user took back.
    func testAnUndoneSendPutBackIsRefused() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await q.write { db in try db.execute(sql: "CREATE TABLE saved_rows AS SELECT * FROM send_outbox") }
        _ = try await s.claimOutboxForUndo(id: "o1")
        try await q.write { db in try db.execute(sql: "INSERT INTO send_outbox SELECT * FROM saved_rows") }
        let o = try await s.outboxEntries()
        XCTAssertTrue(o.isEmpty)
        // And after a relaunch, from the ledger the keychain kept. (Changed 2026-12-20: the refused
        // row is no longer deleted, so it is still there to read.)
        try await q.write { db in try db.execute(sql: "INSERT OR IGNORE INTO send_outbox SELECT * FROM saved_rows") }
        let later = try await launch(q).outboxEntries()
        XCTAssertTrue(later.isEmpty)
    }

    func testAnAppliedChangePutBackIsRefused() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        try await q.write { db in try db.execute(sql: "CREATE TABLE saved_rows AS SELECT * FROM pending_mutation") }
        let row = try await s.pendingMutations()
        try await s.deleteMutation(id: row[0].id)   // what the flusher does once Gmail took it
        try await q.write { db in try db.execute(sql: "INSERT INTO pending_mutation SELECT * FROM saved_rows") }
        let p = try await launch(q).pendingMutations()
        XCTAssertTrue(p.isEmpty)
    }

    // MARK: Rows from an older build (design section 5: no special path)

    /// The last migration before the MAC column. Named, so a later migration does not move it.
    private static let previousSchema = "addSenderAuthenticated"

    private func oldStoreWithQueuedWork() throws -> DatabaseQueue {
        let q = try DatabaseQueue()
        try MailStore.migrator.migrate(q, upTo: Self.previousSchema)
        try q.write { db in
            try db.execute(sql: "INSERT INTO thread (id, accountId) VALUES ('T1', ?)", arguments: [Account.migratedID])
            try db.execute(sql: "INSERT INTO message (id, threadId, accountId, hasAttachments) VALUES ('M1', 'T1', ?, 0)",
                           arguments: [Account.migratedID])
            try db.execute(sql: """
                INSERT INTO pending_mutation (id, accountId, messageId, addLabels, removeLabels, attempts, createdAt, operation)
                VALUES ('p1', ?, 'M1', 'TRASH', 'INBOX', 0, ?, 'trash')
                """, arguments: [Account.migratedID, Date()])
            try db.execute(sql: """
                INSERT INTO send_outbox (id, accountId, draftId, toSummary, subject, status, attempts, createdAt)
                VALUES ('o1', ?, 'd1', 'a', 's', 'queued', 0, ?)
                """, arguments: [Account.migratedID, Date()])
        }
        return q
    }

    /// An older build's rows carry no MAC, so they take the ordinary fail-visible path: the send
    /// waits for the user's OK, the change is removed and reported. Nothing signs them.
    func testRowsFromAnOlderBuildFailVisibly() async throws {
        let q = try oldStoreWithQueuedWork()
        let s = try launch(q)
        let sendable = try await s.outboxEntries()
        XCTAssertTrue(sendable.isEmpty)
        let listed = try await s.outboxListing()
        XCTAssertEqual(listed.map(\.entry.id), ["o1"])
        XCTAssertEqual(listed.first?.needsYourOK, true)
        let p = try await s.pendingMutations()
        XCTAssertTrue(p.isEmpty)
        XCTAssertEqual(s.takeQueueNotices(), [.changesNotSent(1)])
        let mac = try await q.read { db in try String?.fetchOne(db, sql: "SELECT mac FROM send_outbox") }
        XCTAssertNil(mac ?? nil, "an older build's row was signed")
    }

    /// The decision to sign is never the database's: nothing a program writes there (a marker
    /// table, say) gets its row signed.
    func testNothingInTheDatabaseCanAskForARowToBeSigned() async throws {
        let q = try DatabaseQueue()
        _ = try launch(q)
        try await q.write { db in
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS queue_legacy_sign (owed INTEGER NOT NULL)")
            try db.execute(sql: "INSERT INTO queue_legacy_sign (owed) VALUES (1)")
        }
        try await injectOutbox(q)
        let o = try await launch(q).outboxEntries()
        XCTAssertTrue(o.isEmpty)
    }

    // MARK: Second review of signed-queue

    /// Hole 4: Undo must revoke the row whatever the database says its status is. A program that
    /// set the row to 'sending' must not keep its id live for a later replay.
    func testUndoRevokesARowAProgramMarkedSending() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await q.write { db in
            try db.execute(sql: "UPDATE send_outbox SET status = 'sending'")
            try db.execute(sql: "CREATE TABLE saved_rows AS SELECT * FROM send_outbox")
        }
        let undone = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertTrue(undone)
        let gone = try await q.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM send_outbox") }
        XCTAssertEqual(gone, 0)
        try await q.write { db in
            try db.execute(sql: "INSERT INTO send_outbox SELECT * FROM saved_rows")
            try db.execute(sql: "UPDATE send_outbox SET status = 'queued'")
        }
        let o = try await launch(q).outboxEntries()
        XCTAssertTrue(o.isEmpty)
    }

    /// A row THIS process claimed for sending is on its way to Gmail: Undo is too late.
    func testUndoIsTooLateForARowThisProcessIsSending() async throws {
        let s = try launch(DatabaseQueue())
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        let claimed = try await s.claimOutboxForSending(id: "o1")
        XCTAssertTrue(claimed)
        let undone = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertFalse(undone)
    }

    /// Hole 6: deleting an account takes its queued rows out of the ledger at once, not at the next
    /// launch's prune (which reads the database).
    func testRemovingAnAccountRevokesItsQueuedRows() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        try await q.write { db in
            try db.execute(sql: "CREATE TABLE saved_o AS SELECT * FROM send_outbox")
            try db.execute(sql: "CREATE TABLE saved_p AS SELECT * FROM pending_mutation")
            try db.execute(sql: "CREATE TABLE saved_a AS SELECT * FROM account")
        }
        try await s.removeAccount(id: Account.migratedID)
        // The account and its messages back, so a put-back change has its message.
        try await q.write { db in try db.execute(sql: "INSERT INTO account SELECT * FROM saved_a") }
        try await seed(s)
        try await q.write { db in
            try db.execute(sql: "INSERT INTO send_outbox SELECT * FROM saved_o")
            try db.execute(sql: "INSERT INTO pending_mutation SELECT * FROM saved_p")
        }
        let o = try await s.outboxEntries()
        let p = try await s.pendingMutations()
        XCTAssertTrue(o.isEmpty)
        XCTAssertTrue(p.isEmpty)
    }

    func testDeletingMessagesRevokesTheirQueuedChanges() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        try await q.write { db in try db.execute(sql: "CREATE TABLE saved_p AS SELECT * FROM pending_mutation") }
        try await s.deleteMessages(ids: ["M1"], accountId: Account.migratedID)
        try await seed(s)
        try await q.write { db in try db.execute(sql: "INSERT INTO pending_mutation SELECT * FROM saved_p") }
        let p = try await s.pendingMutations()
        XCTAssertTrue(p.isEmpty)
    }

    /// Hole 7: a ledger that could not be read is never written over. Changed 2026-12-21 (one
    /// writer): this launch then keeps a ledger in memory under a stand-in key, and the stored one is
    /// not touched, whatever this launch queues.
    func testALedgerThatFailedToLoadIsNeverSaved() async throws {
        keychain.ledger.unreadable = true
        let q = try DatabaseQueue()
        let s = try launch(q)
        XCTAssertEqual(s.queueProtectionMode, .temporary)
        keychain.ledger.unreadable = false
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        s.prepareQueueForQuit()
        XCTAssertEqual(keychain.ledger.saves, 0)
    }

    // MARK: Third review of signed-queue

    /// A: the claim checks the signer, not only the row's status.
    func testAnUnsignedRowCannotBeClaimedForSending() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await injectOutbox(q)
        let claimed = try await s.claimOutboxForSending(id: "evil")
        XCTAssertFalse(claimed)
    }

    /// A: once a send has finished, Undo is false, even when a program has put the row back.
    func testUndoAfterACompletedSendIsFalse() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await q.write { db in try db.execute(sql: "CREATE TABLE saved_rows AS SELECT * FROM send_outbox") }
        let claimed = try await s.claimOutboxForSending(id: "o1")
        XCTAssertTrue(claimed)
        try await s.deleteOutboxEntry(id: "o1")   // sent
        let plain = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertFalse(plain)
        try await q.write { db in try db.execute(sql: "INSERT INTO send_outbox SELECT * FROM saved_rows") }
        let putBack = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertFalse(putBack, "Undo reported success for mail that was sent")
    }

    /// A: an id Undo already took back cannot be taken back again by a row put back.
    func testASecondUndoOfTheSameIdIsFalse() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await q.write { db in try db.execute(sql: "CREATE TABLE saved_rows AS SELECT * FROM send_outbox") }
        let first = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertTrue(first)
        try await q.write { db in try db.execute(sql: "INSERT INTO send_outbox SELECT * FROM saved_rows") }
        let second = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertFalse(second)
    }

    /// A: claim and Undo race; exactly one of them wins, every time.
    func testClaimAndUndoInterleavedHaveExactlyOneWinner() async throws {
        let s = try launch(DatabaseQueue())
        for i in 0..<40 {
            let id = "o\(i)"
            try await s.insertOutbox(outbox(id: id, draftId: "d\(i)"))
            async let claim = s.claimOutboxForSending(id: id)
            async let undo = s.claimOutboxForUndo(id: id)
            let (c, u) = try await (claim, undo)
            XCTAssertTrue(c != u, "claim \(c), undo \(u) for \(id)")
            if c { try await s.deleteOutboxEntry(id: id) }
        }
    }

    /// B: removing an account revokes by what the ledger knows, not by what the database holds.
    /// A program that hid a row before the removal and puts it back after still gets nothing.
    func testRemovingAnAccountRevokesARowHiddenFromTheDatabase() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await q.write { db in
            try db.execute(sql: "CREATE TABLE saved_o AS SELECT * FROM send_outbox")
            try db.execute(sql: "CREATE TABLE saved_a AS SELECT * FROM account")
            try db.execute(sql: "DELETE FROM send_outbox")
        }
        try await s.removeAccount(id: Account.migratedID)
        try await q.write { db in
            try db.execute(sql: "INSERT INTO account SELECT * FROM saved_a")
            try db.execute(sql: "INSERT INTO send_outbox SELECT * FROM saved_o")
        }
        let o = try await s.outboxEntries()
        XCTAssertTrue(o.isEmpty)
    }

    // MARK: Final round

    /// A claim whose write fails after the row was marked in flight must not leave the mark: the
    /// row would refuse Undo and be sent later.
    func testAClaimWhoseWriteFailsLeavesTheRowUndoable() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await q.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_claim BEFORE UPDATE OF status ON send_outbox
                BEGIN SELECT RAISE(ABORT, 'no'); END
                """)
        }
        do {
            _ = try await s.claimOutboxForSending(id: "o1")
            XCTFail("the claim should have thrown")
        } catch {}
        try await q.write { db in try db.execute(sql: "DROP TRIGGER fail_claim") }
        let undone = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertTrue(undone)
    }

    // MARK: Fix round 2026-12-20: fail visible, never silent

    private func count(_ q: DatabaseQueue, _ table: String) async throws -> Int {
        try await q.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0 }
    }

    /// The rule: a send that fails the check is not deleted. It waits in the Outbox as "Needs your OK".
    func testARefusedSendWaitsForTheUsersOK() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await injectOutbox(q)
        let sendable = try await s.outboxEntries()
        XCTAssertTrue(sendable.isEmpty, "a refused row must not be sent on its own")
        let listed = try await s.outboxListing()
        XCTAssertEqual(listed.map(\.entry.id), ["evil"])
        XCTAssertEqual(listed.first?.needsYourOK, true)
        let left = try await count(q, "send_outbox")
        XCTAssertEqual(left, 1, "a refused send must stay where the user can see it")
    }

    func testDiscardDeletesOnlyTheRow() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await injectOutbox(q)
        try await s.discardOutboxEntry(id: "evil")
        let listed = try await s.outboxListing()
        XCTAssertEqual(listed.map(\.entry.id), ["o1"])
    }

    /// A refused change is not applied; it is removed, and the user hears about it once.
    func testARefusedChangeIsRemovedAndReportedOnce() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        try await q.write { db in
            try db.execute(sql: """
                INSERT INTO pending_mutation (id, accountId, messageId, addLabels, removeLabels, attempts, createdAt, operation)
                VALUES ('evil', ?, 'M1', 'TRASH', 'INBOX', 0, ?, 'trash')
                """, arguments: [Account.migratedID, Date()])
        }
        let p = try await s.pendingMutations()
        XCTAssertTrue(p.isEmpty)
        let left = try await count(q, "pending_mutation")
        XCTAssertEqual(left, 0)
        XCTAssertEqual(s.takeQueueNotices(), [.changesNotSent(1)])
        _ = try await s.pendingMutations()
        XCTAssertEqual(s.takeQueueNotices(), [], "once per occurrence, not per read")
    }

    // MARK: M3, keychain writes per action

    /// Archiving 300 three-message conversations as one action writes the ledger a handful of times,
    /// not once per message; and the flush that drains it once.
    func testABulkActionAndItsFlushWriteTheLedgerAFewTimes() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        let threads = (0..<300).map { Thread(id: "T\($0)") }
        try await s.upsertThreads(threads)
        let messages = threads.flatMap { t in (0..<3).map { Message(id: "\(t.id)-\($0)", threadId: t.id) } }
        try await s.upsertMessages(messages)
        try await s.upsertMessageLabels(messages.map { MessageLabel(messageId: $0.id, labelId: "INBOX") })
        let before = keychain.ledger.saves
        try await s.queueBatch {
            for t in threads {
                _ = try await s.applyLabelChange(threadID: t.id, accountId: Account.migratedID, add: [], remove: ["INBOX"])
            }
        }
        let archiveSaves = keychain.ledger.saves - before
        XCTAssertLessThanOrEqual(archiveSaves, 6, "one keychain write per message is \(messages.count)")
        let queued = try await s.pendingMutations()
        XCTAssertEqual(queued.count, 900)
        let beforeFlush = keychain.ledger.saves
        try await s.queueBatch {
            for m in queued { try await s.deleteMutation(id: m.id) }
        }
        XCTAssertLessThanOrEqual(keychain.ledger.saves - beforeFlush, 1)
    }

    // MARK: M4, the ledger before the row

    func testAFailedLedgerSaveOnEnqueueWritesNoRowAndThrows() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        keychain.ledger.failSaves = true
        do {
            try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
            XCTFail("the send was queued with no ledger entry")
        } catch {}
        do {
            _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
            XCTFail("the change was queued with no ledger entry")
        } catch {}
        let sends = try await count(q, "send_outbox")
        let changes = try await count(q, "pending_mutation")
        XCTAssertEqual(sends, 0)
        XCTAssertEqual(changes, 0)
        let labels = try await s.labelIDs(forMessage: "M1", accountId: Account.migratedID)
        XCTAssertEqual(labels, ["INBOX"], "the optimistic write rolls back with the refused enqueue")
    }

    /// The id is in the stored ledger before the row is: a crash right after the insert loses nothing.
    func testTheStoredLedgerHoldsTheIdBeforeTheRowIsWritten() async throws {
        final class Watching: QueueLedgerStore, @unchecked Sendable {
            let inner = InMemoryQueueLedger()
            var onSave: ([String: QueueLedgerRow]) -> Void = { _ in }
            func load() -> QueueLedgerLoad { inner.load() }
            func save(_ rows: [String: QueueLedgerRow], generation: Int) -> Bool {
                onSave(rows); return inner.save(rows, generation: generation)
            }
        }
        let q = try DatabaseQueue()
        let ledger = Watching()
        var p = keychain.protection()
        p.ledger = ledger
        let s = try MailStore(q, queue: p)
        var rowsWhenFirstSaved: Int?
        ledger.onSave = { rows in
            guard rows["o1"] != nil, rowsWhenFirstSaved == nil else { return }
            rowsWhenFirstSaved = try? q.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM send_outbox WHERE id = 'o1'") }
        }
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        XCTAssertEqual(rowsWhenFirstSaved, 0, "o1 was written before its id was kept")
    }

    // MARK: L6, Undo's revocation

    func testAnUndoWhoseLedgerSaveFailedIsSavedLater() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        keychain.ledger.failSaves = true
        let undone = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertTrue(undone)
        XCTAssertNotNil(keychain.ledger.stored["o1"])
        keychain.ledger.failSaves = false
        s.prepareQueueForQuit()
        XCTAssertNil(keychain.ledger.stored["o1"], "the revocation was dropped when its save failed")
    }

    // MARK: L7, deleteMutation

    func testAChangeWhoseDeleteFailsStaysQueued() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        let row = try await s.pendingMutations()
        try await q.write { db in
            try db.execute(sql: "CREATE TRIGGER no_delete BEFORE DELETE ON pending_mutation BEGIN SELECT RAISE(ABORT, 'no'); END")
        }
        do { try await s.deleteMutation(id: row[0].id); XCTFail("the delete should have thrown") } catch {}
        try await q.write { db in try db.execute(sql: "DROP TRIGGER no_delete") }
        let p = try await s.pendingMutations()
        XCTAssertEqual(p.count, 1, "the change was revoked though its row stayed, then dropped")
    }

    // MARK: L8, what the Outbox shows

    func testAnEditedRecipientOrSubjectIsNotSent() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await q.write { db in try db.execute(sql: "UPDATE send_outbox SET toSummary = 'someone else', subject = 'other'") }
        let sendable = try await s.outboxEntries()
        XCTAssertTrue(sendable.isEmpty)
        let listed = try await s.outboxListing()
        XCTAssertEqual(listed.first?.needsYourOK, true)
    }

    func testASendingStatusNobodyIsSendingShowsAsQueued() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.resetSendingOutboxRowsOnce()
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await q.write { db in try db.execute(sql: "UPDATE send_outbox SET status = 'sending'") }
        let listed = try await s.outboxListing()
        XCTAssertEqual(listed.first?.displayStatus, "queued")
        let claimed = try await s.claimOutboxForSending(id: "o1")
        _ = claimed
        try await q.write { db in try db.execute(sql: "UPDATE send_outbox SET status = 'queued'") }
        let claimedNow = try await s.claimOutboxForSending(id: "o1")
        XCTAssertTrue(claimedNow)
        let sending = try await s.outboxListing()
        XCTAssertEqual(sending.first?.displayStatus, "sending")
    }

    // MARK: L9, Cancel on a row a crash left sending

    func testCancelRefusesARowACrashLeftSendingUntilTheReset() async throws {
        let q = try DatabaseQueue()
        let first = try launch(q)
        try await first.insertOutbox(outbox(id: "o1", draftId: "d1"))
        let claimed = try await first.claimOutboxForSending(id: "o1")
        XCTAssertTrue(claimed)                      // then the app crashed mid-send
        let s = try launch(q)
        let early = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertFalse(early, "the send may have gone")
        let rows = try await count(q, "send_outbox")
        XCTAssertEqual(rows, 1)
        try await s.resetSendingOutboxRowsOnce()
        let later = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertTrue(later)
    }

    // MARK: L10, a dev Mac that ran the first signing commit

    func testALeftoverLegacySignTableIsDropped() async throws {
        let q = try DatabaseQueue()
        try MailStore.migrator.migrate(q, upTo: "addQueueMac")
        try await q.write { db in
            try db.execute(sql: "CREATE TABLE queue_legacy_sign (owed INTEGER NOT NULL)")
            try db.execute(sql: "INSERT INTO queue_legacy_sign (owed) VALUES (1)")
        }
        _ = try launch(q)
        let exists = try await q.read { db in try db.tableExists("queue_legacy_sign") }
        XCTAssertFalse(exists)
    }

    // MARK: M5, unprotected and unreadable keys

    /// A build without the keychain group runs its queue as before the signing: nothing is refused,
    /// and old rows go out.
    func testAnUnprotectedBuildSendsOldRows() async throws {
        let q = try oldStoreWithQueuedWork()
        let s = try MailStore(q, queue: .unprotected)
        let o = try await s.outboxEntries()
        let p = try await s.pendingMutations()
        XCTAssertEqual(o.map(\.id), ["o1"])
        XCTAssertEqual(p.map(\.id), ["p1"])
        XCTAssertEqual(s.queueProtectionMode, .unprotected)
        try await s.insertOutbox(outbox(id: "o2", draftId: "d2"))
        let again = try await MailStore(q, queue: .unprotected).outboxEntries()
        XCTAssertEqual(Set(again.map(\.id)), ["o1", "o2"])
    }

    /// A key that is there but unreadable: this launch says so once, sends earlier rows only with the
    /// user's OK, and keeps earlier changes (not removed, not applied). Changed 2026-12-21: changes
    /// wait, as the design's table says.
    func testAnUnreadableKeyFailsVisibly() async throws {
        let q = try DatabaseQueue()
        let real = try launch(q)
        try await seed(real)
        try await real.insertOutbox(outbox(id: "o1", draftId: "d1"))
        _ = try await real.trash(messageID: "M1", accountId: Account.migratedID)
        let s = try MailStore(q, queue: .ephemeral(mode: .keyUnreadable))
        let sendable = try await s.outboxEntries()
        XCTAssertTrue(sendable.isEmpty)
        let listed = try await s.outboxListing()
        XCTAssertEqual(listed.first?.needsYourOK, true)
        let changes = try await s.pendingMutations()
        XCTAssertTrue(changes.isEmpty, "a change was applied under a stand-in key")
        let left = try await count(q, "pending_mutation")
        XCTAssertEqual(left, 1, "a change was removed because the key could not be read")
        XCTAssertEqual(s.takeQueueNotices(), [.protectionUnreadable])
        let p = try await launch(q).pendingMutations()
        XCTAssertEqual(p.count, 1, "the real key applies it on a later launch")
    }

    // MARK: One writer (design 2026-12-21, sections 3 and 4)

    /// A second copy on the same store and keychain (the instance lock deleted, say) is detected by
    /// the ledger's generation, not merged: the copy that finds another's write stops queueing with
    /// an error that says why, and writes nothing over the other's set.
    func testASecondWriterIsDetectedAndThisCopyStopsQueueing() async throws {
        let q = try DatabaseQueue()
        let a = try launch(q)
        let b = try launch(q)
        try await seed(a)
        try await a.insertOutbox(outbox(id: "o1", draftId: "d1"))
        let storedByA = keychain.ledger.stored
        let generationByA = keychain.ledger.generation
        do {
            try await b.insertOutbox(outbox(id: "o2", draftId: "d2"))
            XCTFail("the second copy queued a send over the first one's ledger")
        } catch let error as QueueLedgerError {
            XCTAssertEqual(error, .anotherCopy)
            XCTAssertTrue(error.localizedDescription.contains("Another copy of Farnsworth is open"))
            XCTAssertFalse(error.localizedDescription.contains("\u{2014}"))
        }
        do {
            _ = try await b.trash(messageID: "M1", accountId: Account.migratedID)
            XCTFail("the second copy queued a change")
        } catch let error as QueueLedgerError {
            XCTAssertEqual(error, .anotherCopy)
        }
        XCTAssertEqual(keychain.ledger.stored, storedByA, "the second copy wrote over the first one's set")
        XCTAssertEqual(keychain.ledger.generation, generationByA)
        let sends = try await count(q, "send_outbox")
        XCTAssertEqual(sends, 1)
        b.prepareQueueForQuit()
        XCTAssertEqual(keychain.ledger.stored, storedByA, "the second copy saved at quit")
    }

    /// Once it has seen another copy's write, this copy deletes nothing it does not know: the other
    /// copy's queued change waits instead of being refused and removed.
    func testAfterASecondWriterNothingQueuedIsDeleted() async throws {
        let q = try DatabaseQueue()
        let a = try launch(q)
        let b = try launch(q)
        try await seed(a)
        _ = try await a.trash(messageID: "M1", accountId: Account.migratedID)
        try? await b.insertOutbox(outbox(id: "o2", draftId: "d2"))   // finds A's write
        let fromB = try await b.pendingMutations()
        XCTAssertTrue(fromB.isEmpty, "the second copy applied a change it does not know")
        let left = try await count(q, "pending_mutation")
        XCTAssertEqual(left, 1, "the second copy removed the first one's queued change")
        let fromA = try await a.pendingMutations()
        XCTAssertEqual(fromA.count, 1)
    }

    /// At open the ledger is pruned against the tables: a change deleted with its message by the
    /// cascade (in a run that did not save the revocation) leaves the set, so a copy of the row put
    /// back later is refused.
    func testTheLedgerIsPrunedAtOpenAgainstTheTables() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        let id = try await q.read { db in try String.fetchOne(db, sql: "SELECT id FROM pending_mutation") }
        try await q.write { db in
            try db.execute(sql: "CREATE TABLE saved_p AS SELECT * FROM pending_mutation")
            try db.execute(sql: "DELETE FROM message WHERE id = 'M1'")   // the cascade; no revocation
        }
        XCTAssertNotNil(keychain.ledger.stored[id ?? ""], "the fixture must leave the id stored")
        let next = try launch(q)
        XCTAssertNil(keychain.ledger.stored[id ?? ""], "an id whose row is gone survived the open")
        try await seed(next)
        try await q.write { db in try db.execute(sql: "INSERT INTO pending_mutation SELECT * FROM saved_p") }
        let p = try await next.pendingMutations()
        XCTAssertTrue(p.isEmpty, "a change deleted by the cascade came back")
        XCTAssertEqual(next.takeQueueNotices(), [.changesNotSent(1)])
    }

    /// Reserved ids with no row are dropped at open (no other process can be using them); a row's
    /// own id is kept.
    func testReservedIdsWithNoRowAreDroppedAtOpen() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        XCTAssertGreaterThan(keychain.ledger.stored.values.count { $0.isReserved }, 0, "the fixture must reserve a block")
        _ = try launch(q)
        XCTAssertEqual(keychain.ledger.stored.values.count { $0.isReserved }, 0)
        XCTAssertEqual(keychain.ledger.stored.count, 1)
        let p = try await launch(q).pendingMutations()
        XCTAssertEqual(p.count, 1)
    }

    /// A removal whose save fails (here an Undo) still happens: the id leaves the set in memory at
    /// once, so this process refuses a copy put back, and the next write stores it.
    func testAFailedRemovalSaveStillRefusesTheReplayAndIsRetried() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await q.write { db in try db.execute(sql: "CREATE TABLE saved_rows AS SELECT * FROM send_outbox") }
        keychain.ledger.failSaves = true
        let undone = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertTrue(undone)
        XCTAssertNotNil(keychain.ledger.stored["o1"], "the fixture must fail the save")
        try await q.write { db in try db.execute(sql: "INSERT INTO send_outbox SELECT * FROM saved_rows") }
        let sendable = try await s.outboxEntries()
        XCTAssertTrue(sendable.isEmpty, "this process sent a send it had undone")
        let claimed = try await s.claimOutboxForSending(id: "o1")
        XCTAssertFalse(claimed)
        keychain.ledger.failSaves = false
        try await s.insertOutbox(outbox(id: "o2", draftId: "d2"))   // the next write
        XCTAssertNil(keychain.ledger.stored["o1"], "the revocation was not retried with the next write")
        XCTAssertNotNil(keychain.ledger.stored["o2"])
    }

    /// A ledger that cannot be read at open: nothing is replaced and nothing is removed. Queued sends
    /// wait as "Needs your OK", queued changes wait (not applied), and the user is told once.
    func testALedgerUnreadableAtOpenLeavesEverythingWaiting() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        let stored = keychain.ledger.stored
        keychain.ledger.unreadable = true
        let blind = try launch(q)
        keychain.ledger.unreadable = false
        let sendable = try await blind.outboxEntries()
        let changes = try await blind.pendingMutations()
        let claimed = try await blind.claimOutboxForSending(id: "o1")
        XCTAssertTrue(sendable.isEmpty)
        XCTAssertTrue(changes.isEmpty)
        XCTAssertFalse(claimed)
        let listed = try await blind.outboxListing()
        XCTAssertEqual(listed.first?.needsYourOK, true)
        let left = try await count(q, "pending_mutation")
        XCTAssertEqual(left, 1, "an unreadable ledger removed a change")
        XCTAssertEqual(blind.takeQueueNotices(), [.protectionUnreadable])
        _ = try await blind.pendingMutations()
        XCTAssertEqual(blind.takeQueueNotices(), [], "said once")
        blind.prepareQueueForQuit()
        XCTAssertEqual(keychain.ledger.stored, stored, "the stored ledger was replaced")
        let later = try launch(q)
        let o = try await later.outboxEntries()
        let p = try await later.pendingMutations()
        XCTAssertEqual(o.map(\.id), ["o1"])
        XCTAssertEqual(p.count, 1)
    }

    // MARK: Security review of the one-writer branch (2026-12-21)

    /// A first copy with a queued send and change, and a second copy opened after it on the same
    /// store and keychain. The second one's open writes the ledger (its prune drops the first one's
    /// unused reserved ids), so the FIRST copy is the stale one.
    private func twoCopies(_ q: DatabaseQueue) async throws -> (stale: MailStore, current: MailStore) {
        let a = try launch(q)
        try await seed(a)
        try await a.insertOutbox(outbox(id: "o1", draftId: "d1"))
        _ = try await a.trash(messageID: "M1", accountId: Account.migratedID)
        let generation = keychain.ledger.generation
        let b = try launch(q)
        XCTAssertGreaterThan(keychain.ledger.generation, generation, "the fixture needs the second open to write")
        return (a, b)
    }

    /// 1: a copy that saw another copy's write stops SENDING and APPLYING too, not only queueing:
    /// rows still in its in-memory set are no longer accepted.
    func testAStaleCopyThatFoundAnotherWriteStopsSendingAndApplying() async throws {
        let q = try DatabaseQueue()
        let (stale, _) = try await twoCopies(q)
        try? await stale.insertOutbox(outbox(id: "o3", draftId: "d3"))      // finds the other's write
        XCTAssertTrue(stale.queueSigner.anotherCopyDetected, "the fixture must flag the stale copy")
        let claimed = try await stale.claimOutboxForSending(id: "o1")
        XCTAssertFalse(claimed, "a stale copy still claims")
        let sendable = try await stale.outboxEntries()
        XCTAssertTrue(sendable.isEmpty, "a stale copy still sends")
        let changes = try await stale.pendingMutations()
        XCTAssertTrue(changes.isEmpty, "a stale copy still applies")
        let left = try await count(q, "pending_mutation")
        XCTAssertEqual(left, 1)
    }

    /// 1: the stored generation is checked when a flush starts, so a stale copy that has not
    /// written since stops at its next flush.
    func testAFlushChecksTheStoredGeneration() async throws {
        let q = try DatabaseQueue()
        let (stale, current) = try await twoCopies(q)
        let sendable = try await stale.outboxEntries()
        XCTAssertTrue(sendable.isEmpty, "a flush in a stale copy sent a row")
        XCTAssertTrue(stale.queueSigner.anotherCopyDetected)
        let changes = try await stale.pendingMutations()
        XCTAssertTrue(changes.isEmpty)
        let fromCurrent = try await current.outboxEntries()
        XCTAssertEqual(fromCurrent.map(\.id), ["o1"], "the copy that wrote last carries on")
        let changesFromCurrent = try await current.pendingMutations()
        XCTAssertEqual(changesFromCurrent.count, 1)
    }

    /// 1: a flush that cannot read the stored ledger accepts nothing and removes nothing.
    func testAFlushThatCannotReadTheLedgerAcceptsNothing() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        keychain.ledger.unreadable = true
        let sendable = try await s.outboxEntries()
        let changes = try await s.pendingMutations()
        XCTAssertTrue(sendable.isEmpty)
        XCTAssertTrue(changes.isEmpty)
        let left = try await count(q, "pending_mutation")
        XCTAssertEqual(left, 1, "an unreadable ledger removed a change")
        keychain.ledger.unreadable = false
        let later = try await s.outboxEntries()
        XCTAssertEqual(later.map(\.id), ["o1"])
        XCTAssertFalse(s.queueSigner.anotherCopyDetected)
    }

    /// The real ledger and a launch that could not read it at open (a stand-in).
    private func standInLaunch(_ q: DatabaseQueue) throws -> MailStore {
        keychain.ledger.unreadable = true
        defer { keychain.ledger.unreadable = false }
        let s = try launch(q)
        XCTAssertEqual(s.queueProtectionMode, .temporary)
        return s
    }

    /// 2 (restores a deleted regression test, adapted): Discard in a launch whose ledger was
    /// unreadable at open reaches the real ledger once it can be read, so a copy put back later is
    /// refused.
    func testADiscardWhileTheLedgerWasUnreadableReachesItLater() async throws {
        let q = try DatabaseQueue()
        let first = try launch(q)
        try await first.insertOutbox(outbox(id: "o1", draftId: "d1"))
        try await first.insertOutbox(outbox(id: "o2", draftId: "d2"))
        try await q.write { db in try db.execute(sql: "CREATE TABLE saved_rows AS SELECT * FROM send_outbox WHERE id = 'o1'") }
        let generation = keychain.ledger.generation
        let second = try standInLaunch(q)
        try await second.discardOutboxEntry(id: "o1")
        XCTAssertNil(keychain.ledger.stored["o1"], "the discard did not reach the real ledger")
        XCTAssertNotNil(keychain.ledger.stored["o2"])
        XCTAssertEqual(keychain.ledger.generation, generation + 1)
        try await q.write { db in try db.execute(sql: "INSERT INTO send_outbox SELECT * FROM saved_rows") }
        let o = try await launch(q).outboxEntries()
        XCTAssertEqual(o.map(\.id), ["o2"], "a discarded send came back")
    }

    /// 2: a Discard that cannot reach the real ledger does not happen: it throws, and the row stays
    /// where the user sees it.
    func testADiscardThatCannotReachTheLedgerIsRefusedAndTheRowStays() async throws {
        let q = try DatabaseQueue()
        let first = try launch(q)
        try await first.insertOutbox(outbox(id: "o1", draftId: "d1"))
        let second = try standInLaunch(q)
        keychain.ledger.unreadable = true
        do {
            try await second.discardOutboxEntry(id: "o1")
            XCTFail("a discard that could not be stored was reported done")
        } catch {}
        let listed = try await second.outboxListing()
        XCTAssertEqual(listed.map(\.entry.id), ["o1"])
        keychain.ledger.unreadable = false
        XCTAssertNotNil(keychain.ledger.stored["o1"])
    }

    /// 2: an Undo of a row from an earlier launch, in a stand-in launch, neither succeeds nor
    /// deletes the row.
    func testUndoOfAnEarlierRowInAStandInLaunchKeepsTheRow() async throws {
        let q = try DatabaseQueue()
        let first = try launch(q)
        try await first.insertOutbox(outbox(id: "o1", draftId: "d1"))
        let second = try standInLaunch(q)
        let undone = try await second.claimOutboxForUndo(id: "o1")
        XCTAssertFalse(undone)
        let rows = try await count(q, "send_outbox")
        XCTAssertEqual(rows, 1, "the row was deleted while its id stayed live")
    }

    /// 2 (restores a deleted regression test, adapted): removing an account in a stand-in launch
    /// reaches the real ledger before its rows go. Changed 2026-12-21 (third review): while the real
    /// ledger cannot be reached the removal is refused and the rows stay; once it can, it goes through.
    func testRemovingAnAccountWhileTheLedgerWasUnreadableReachesItLater() async throws {
        let q = try DatabaseQueue()
        let first = try launch(q)
        try await first.insertOutbox(outbox(id: "o1", draftId: "d1"))
        let second = try standInLaunch(q)
        keychain.ledger.unreadable = true
        do {
            try await second.removeAccount(id: Account.migratedID)
            XCTFail("a removal that could not be stored was reported done")
        } catch {}
        let kept = try await count(q, "send_outbox")
        XCTAssertEqual(kept, 1)
        keychain.ledger.unreadable = false
        try await second.removeAccount(id: Account.migratedID)
        XCTAssertNil(keychain.ledger.stored["o1"], "the removal never reached the real ledger")
        let gone = try await count(q, "send_outbox")
        XCTAssertEqual(gone, 0)
    }

    // MARK: Third review (2026-12-21): the same two guards on every path

    /// 1: on a protected launch too, a Discard whose revocation cannot be saved is refused and the
    /// row stays, still live.
    func testADiscardWhoseSaveFailsIsRefusedOnAProtectedLaunch() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        keychain.ledger.failSaves = true
        do {
            try await s.discardOutboxEntry(id: "o1")
            XCTFail("a discard that could not be saved was reported done")
        } catch let error as QueueLedgerError {
            XCTAssertEqual(error, .notSaved)
        }
        keychain.ledger.failSaves = false
        let o = try await s.outboxEntries()
        XCTAssertEqual(o.map(\.id), ["o1"], "a refused discard took the row or its id")
        try await s.discardOutboxEntry(id: "o1")
        XCTAssertNil(keychain.ledger.stored["o1"])
        let rows = try await count(q, "send_outbox")
        XCTAssertEqual(rows, 0)
    }

    /// 1: Remove Account saves its revocations before the rows go; a save that fails refuses it.
    func testARemovalWhoseSaveFailsIsRefusedAndKeepsTheQueue() async throws {
        let q = try DatabaseQueue()
        let s = try launch(q)
        try await seed(s)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        keychain.ledger.failSaves = true
        do {
            try await s.removeAccount(id: Account.migratedID)
            XCTFail("a removal that could not be saved was reported done")
        } catch {}
        keychain.ledger.failSaves = false
        let o = try await s.outboxEntries()
        let p = try await s.pendingMutations()
        XCTAssertEqual(o.map(\.id), ["o1"], "a refused removal lost a queued send")
        XCTAssertEqual(p.count, 1, "a refused removal lost a queued change")
    }

    /// (a) on every user path: a stale copy refuses Discard, Undo and Remove Account visibly
    /// (another-copy error), keeps every row, and tells the status line once.
    func testAStaleCopyRefusesDiscardUndoAndRemoval() async throws {
        let q = try DatabaseQueue()
        let (stale, current) = try await twoCopies(q)
        do {
            try await stale.discardOutboxEntry(id: "o1")
            XCTFail("a stale copy discarded")
        } catch let error as QueueLedgerError { XCTAssertEqual(error, .anotherCopy) }
        do {
            _ = try await stale.claimOutboxForUndo(id: "o1")
            XCTFail("a stale copy undid")
        } catch let error as QueueLedgerError { XCTAssertEqual(error, .anotherCopy) }
        do {
            try await stale.removeAccount(id: Account.migratedID)
            XCTFail("a stale copy removed an account")
        } catch let error as QueueLedgerError { XCTAssertEqual(error, .anotherCopy) }
        let sends = try await count(q, "send_outbox")
        let changes = try await count(q, "pending_mutation")
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(stale.takeQueueNotices().filter { $0 == .anotherCopyOpen }.count, 1)
        let fromCurrent = try await current.outboxEntries()
        XCTAssertEqual(fromCurrent.map(\.id), ["o1"])
    }

    /// 2: Undo reads the stored generation first, so a stale copy that has not written since cannot
    /// take back (and delete) a row the other copy holds.
    func testUndoInAStaleCopyChecksTheStoredGenerationFirst() async throws {
        let q = try DatabaseQueue()
        let (stale, _) = try await twoCopies(q)
        XCTAssertFalse(stale.queueSigner.anotherCopyDetected, "the fixture must leave the stale copy unaware")
        let undone = try? await stale.claimOutboxForUndo(id: "o1")
        XCTAssertNotEqual(undone, true)
        let sends = try await count(q, "send_outbox")
        XCTAssertEqual(sends, 1, "a stale copy deleted a row it no longer owns")
    }

    /// Fourth review: a Discard of a row this process is sending is a visible refusal, not a silent
    /// success (Open Draft would then open compose while the send is under way: two sends).
    func testDiscardingARowBeingSentIsRefusedVisibly() async throws {
        for protection in [keychain.protection(), QueueProtection.unprotected] {
            let q = try DatabaseQueue()
            let s = try MailStore(q, queue: protection)
            try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
            let claimed = try await s.claimOutboxForSending(id: "o1")
            XCTAssertTrue(claimed)
            do {
                try await s.discardOutboxEntry(id: "o1")
                XCTFail("a discard of a row being sent was reported done (\(protection.mode))")
            } catch let error as QueueLedgerError {
                XCTAssertEqual(error, .sending)
            }
            let rows = try await count(q, "send_outbox")
            XCTAssertEqual(rows, 1)
        }
    }

    /// Fourth review: a claim cannot land between Discard's in-flight check and its revocation:
    /// while Discard stores its revocation, the row cannot be claimed.
    func testAClaimCannotLandWhileADiscardIsStored() async throws {
        final class Gate: QueueLedgerStore, @unchecked Sendable {
            let inner = InMemoryQueueLedger()
            let onSave = Mutex<(@Sendable () -> Void)?>(nil)
            func load() -> QueueLedgerLoad { inner.load() }
            func save(_ rows: [String: QueueLedgerRow], generation: Int) -> Bool {
                if let f = onSave.withLock({ f -> (@Sendable () -> Void)? in defer { f = nil }; return f }) { f() }
                return inner.save(rows, generation: generation)
            }
        }
        let gate = Gate()
        let q = try DatabaseQueue()
        let s = try MailStore(q, queue: QueueProtection(key: keychain.key, ledger: gate, mode: .protected))
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        let claimedDuring = Mutex<Bool?>(nil)
        gate.onSave.withLock { $0 = {
            // A flush tries to claim the row while Discard's save is under way.
            let r = (try? q.write { db in
                guard let row = try OutboxEntry.fetchOne(db, key: "o1") else { return false }
                return s.queueSigner.beginSend(row)
            }) ?? false
            claimedDuring.withLock { $0 = r }
        } }
        try await s.discardOutboxEntry(id: "o1")
        XCTAssertEqual(claimedDuring.withLock { $0 }, false, "a claim landed while the discard was being stored")
        let rows = try await count(q, "send_outbox")
        XCTAssertEqual(rows, 0)
    }

    /// 4: in unprotected mode Undo answers from the database, not blindly: a row already sent (or
    /// never there) is not undone.
    func testUnprotectedUndoAnswersFromTheDatabase() async throws {
        let s = try MailStore(DatabaseQueue(), queue: .unprotected)
        try await s.insertOutbox(outbox(id: "o1", draftId: "d1"))
        let claimed = try await s.claimOutboxForSending(id: "o1")
        XCTAssertTrue(claimed)
        let whileSending = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertFalse(whileSending)
        try await s.deleteOutboxEntry(id: "o1")
        let afterSent = try await s.claimOutboxForUndo(id: "o1")
        XCTAssertFalse(afterSent, "Undo reported success for mail that was sent")
        let never = try await s.claimOutboxForUndo(id: "nope")
        XCTAssertFalse(never)
        try await s.insertOutbox(outbox(id: "o2", draftId: "d2"))
        let real = try await s.claimOutboxForUndo(id: "o2")
        XCTAssertTrue(real)
    }
}

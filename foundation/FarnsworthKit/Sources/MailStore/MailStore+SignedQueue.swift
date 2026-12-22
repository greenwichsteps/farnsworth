import Foundation
import GRDB

/// One row of the Outbox as the user sees it.
public struct OutboxListing: Sendable, Equatable {
    public var entry: OutboxEntry
    /// The row failed the check (`QueueSigner`): it is not sent until the user chooses Send in the
    /// Outbox ("Needs your OK"), and Discard deletes it (fix round 2026-12-20: fail visible).
    public var needsYourOK: Bool
    /// The status to show. 'sending' only while this process is sending it, or while a crash may
    /// have left it on its way (before `resetSendingOutboxRowsOnce`); a 'sending' a program wrote
    /// reads as 'queued' (L8).
    public var displayStatus: String
}

/// The queue reads that hand rows to the flushers, and the writes that keep the ledger of live rows
/// (`QueueSigner`).
extension MailStore {
    /// How this launch protects the queue.
    public var queueProtectionMode: QueueProtectionMode { queueSigner.mode }

    /// What the user must be told about the queue since the last call: each notice once.
    public func takeQueueNotices() -> [QueueNotice] { queueSigner.takeNotices() }

    /// Runs one user action, or one flush, with ONE ledger save at its end instead of one per row
    /// (fix round M3). The ids its new rows need are still saved before the rows are written
    /// (`QueueSigner.takeID` reserves them in blocks). Nested calls join the outer batch.
    public func queueBatch<T>(isolation: isolated (any Actor)? = #isolation,
                              _ body: () async throws -> T) async rethrows -> T {
        if QueueSigner.batching { return try await body() }
        defer { queueSigner.persist() }
        return try await QueueSigner.$batching.withValue(true, operation: body)
    }

    /// At quit: reserved ids not used go back, and any ledger change not saved yet (a save that
    /// failed, a batch cut short) is saved.
    public func prepareQueueForQuit() {
        queueSigner.releasePool()
        queueSigner.persist()
    }

    /// The outbox rows a flush may send. A row that fails the check is NOT deleted: it waits in
    /// the Outbox as "Needs your OK" (`outboxListing`). One `security` line per refused row, the
    /// first time it is seen (a count only: no ids, no addresses, no content).
    ///
    /// The stored generation is read back first (`QueueSigner.checkStoredGeneration`): another copy's
    /// write stops this one, and a ledger that cannot be read accepts nothing this flush.
    func sendableOutbox(_ rows: [OutboxEntry]) -> [OutboxEntry] {
        guard rows.isEmpty || queueSigner.checkStoredGeneration() else {
            QueueSigner.log.error("queue rows held n=\(rows.count, privacy: .public): the stored ledger could not be read")
            return []
        }
        let v = rows.map(queueSigner.verdict)
        let refused = zip(rows, v).filter { $1 != .accepted }.map(\.0.id)
        let fresh = queueSigner.newlyRefused(refused)
        if fresh > 0 {
            QueueSigner.log.error("refused send_outbox rows n=\(fresh, privacy: .public), kept for the user's OK")
        }
        return zip(rows, v).filter { $1 == .accepted }.map(\.0)
    }

    /// The queued changes a flush may apply. A change that fails the check is removed (changes are
    /// reversible, and sync shows Gmail's state) and counted for one status line
    /// (`QueueNotice.changesNotSent`). One that cannot be judged this launch (a stand-in key, or
    /// another copy's row) is kept, unused.
    func applicableMutations(_ rows: [PendingMutation]) async throws -> [PendingMutation] {
        guard rows.isEmpty || queueSigner.checkStoredGeneration() else {
            QueueSigner.log.error("queue rows held n=\(rows.count, privacy: .public): the stored ledger could not be read")
            return []
        }
        let v = rows.map(queueSigner.verdict)
        let refused = zip(rows, v).filter { $1 == .refused || $1 == .notLive }.map(\.0.id)
        if !refused.isEmpty {
            let signer = queueSigner
            try await dbWriter.write { db in
                try db.execute(sql: "DELETE FROM pending_mutation WHERE id IN (\(databaseQuestionMarks(count: refused.count)))",
                               arguments: StatementArguments(refused))
                signer.revoke(refused)
            }
            queueSigner.persistSoon()
            queueSigner.noteRefusedChanges(refused.count)
            QueueSigner.log.error("refused pending_mutation rows n=\(refused.count, privacy: .public), removed")
        }
        let undecided = v.count { $0 == .undecided }
        if undecided > 0 {
            QueueSigner.log.error("skipped pending_mutation rows n=\(undecided, privacy: .public), kept for a later launch")
        }
        return zip(rows, v).filter { $1 == .accepted }.map(\.0)
    }

    /// Every outbox row of the account, for the Outbox pane: the ones that wait for the user's OK
    /// included.
    /// This copy found another writer of the queue, so it refuses to act on queued rows.
    public var queueHasAnotherWriter: Bool { queueSigner.anotherCopyDetected }

    public func outboxListing(accountId: String = Account.migratedID) async throws -> [OutboxListing] {
        let rows = try await dbWriter.read { db in
            try OutboxEntry.filter(Column("accountId") == accountId).order(Column("createdAt")).fetchAll(db)
        }
        let v = rows.map(queueSigner.verdict)
        let stranded = strandedSending.withLock { $0 }
        return zip(rows, v).map { e, verdict in
            let shown: String
            if e.status == "sending", !queueSigner.isInFlight(e.id), !stranded.contains(e.id) {
                shown = "queued"
            } else {
                shown = e.status
            }
            return OutboxListing(entry: e, needsYourOK: verdict != .accepted, displayStatus: shown)
        }
    }

    /// Discard, chosen by the user on a row that waits for their OK: only the row goes. The Gmail
    /// draft it names stays in Drafts. Never a row this process is sending: that throws `.sending`
    /// (fourth review), checked with the revocation in one step under the signer's lock, and again
    /// inside the delete's write, where it is serialized with the claim.
    ///
    /// The revocation is STORED before the row is deleted (`QueueSigner.revokeDurably`): in this
    /// launch's ledger, or in the real one on a stand-in launch (a row from an earlier launch has
    /// its id only there). If it cannot be stored, or another copy wrote the ledger, this throws and
    /// the row stays, so a copy of it cannot replay after a relaunch and the user does not see it
    /// done (security reviews 2026-12-21).
    public func discardOutboxEntry(id: String) async throws {
        let signer = queueSigner
        try signer.revokeDurably([id], refusingInFlight: true)
        try await dbWriter.write { db in
            guard !signer.isInFlight(id) else { throw QueueLedgerError.sending }
            try db.execute(sql: "DELETE FROM send_outbox WHERE id = ?", arguments: [id])
        }
    }

    /// A write that may queue changes (`MailStore.enqueue` takes each new row's id from the ledger
    /// before inserting it); the ledger's record of what was queued is saved after the transaction,
    /// or at the end of the batch it is in.
    func queueWrite<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        defer { queueSigner.persistSoon() }
        return try await dbWriter.write(body)
    }

    /// Runs at every open, after the migrator, on a protected launch: the ledger forgets ids whose
    /// rows are gone (`QueueSigner.prune`) and the result is saved. Never throws: a read that fails
    /// is logged, nothing is pruned, and the store still opens.
    static func pruneQueueLedger(in writer: any DatabaseWriter, signer: QueueSigner) {
        guard signer.mode == .protected else { return }
        do {
            let (outbox, changes) = try writer.read { db in
                (try OutboxEntry.fetchAll(db), try PendingMutation.fetchAll(db))
            }
            signer.prune(outbox: outbox, changes: changes)
            signer.persist()
        } catch {
            QueueSigner.log.error("queue ledger not pruned at open: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// Whether any queued row carries a MAC: then a missing key is lost, not new, and none is made
    /// (`QueueProtection.resolvingKey`). An unreadable answer counts as yes.
    static func signedRowsExist(_ db: Database) -> Bool {
        (try? Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM send_outbox WHERE mac IS NOT NULL)
                OR EXISTS (SELECT 1 FROM pending_mutation WHERE mac IS NOT NULL)
            """)) ?? true
    }
}

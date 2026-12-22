import Foundation
import GRDB
import Synchronization

extension MailStore {
    /// Signs the row (`QueueSigner`): only a signed row is ever sent on its own.
    /// Its id is SAVED in the ledger first (fix round M4), so a flush reading in between never
    /// refuses it and a crash after the insert loses nothing. If that save fails this throws
    /// (`QueueLedgerError`) and nothing is written: the send stays with the caller.
    public func insertOutbox(_ e: OutboxEntry) async throws {
        var e = e
        e.createdAt = QueueSigner.stored(e.createdAt)
        e.sendAfter = e.sendAfter.map(QueueSigner.stored)
        e.mac = queueSigner.mac(for: e)
        try queueSigner.registerDurably([(e.id, QueueLedgerRow(accountId: e.accountId))])
        do {
            try await dbWriter.write { [e] db in try e.insert(db) }
        } catch {
            queueSigner.revoke([e.id]); queueSigner.persistSoon()
            throw error
        }
    }
    /// Scoped to an account (GRE-205). This is the queue a sender drains, so unqualified it hands
    /// one account's outgoing mail to another account's credentials — a message composed in mailbox
    /// B sent from mailbox A, which the recipient sees and the sender does not. Defaulted, so every
    /// existing caller is unchanged while there is one account.
    ///
    /// Only rows the signer accepts (`sendableOutbox`): this is what `SendOutbox` sends from, and the
    /// values it returns are the ones verified, so an edit to the row after this read changes nothing.
    /// A row it refuses is kept for the user's OK (`outboxListing`), never deleted here.
    public func outboxEntries(accountId: String = Account.migratedID) async throws -> [OutboxEntry] {
        let rows = try await dbWriter.read { db in
            try OutboxEntry.filter(Column("accountId") == accountId)
                .order(Column("createdAt")).fetchAll(db)
        }
        return sendableOutbox(rows)
    }
    /// How many sends actually need the user's attention.
    ///
    /// A row still inside its Undo Send window is EXCLUDED. It is not a send in trouble, it is a send
    /// in progress, and surfacing it put an `Outbox (1)` row in the sidebar for the length of every
    /// single send — next to a Cancel that DELETES the message, one row away from the Undo that keeps
    /// it (review M7).
    ///
    /// `accounts` has no default (GRE-205): this is the sidebar's Outbox badge, and an unscoped count
    /// would show every account's queued sends under whichever mailbox happens to be in view.
    ///
    /// A row that waits for the user's OK (`QueueSigner`) counts whatever its hold says: it needs
    /// them, and its hold is not one Farnsworth can vouch for.
    public func outboxCount(accounts: Set<String>, now: Date = Date()) async throws -> Int {
        let rows = try await dbWriter.read { db in
            try OutboxEntry.filter(accounts.contains(Column("accountId"))).fetchAll(db)
        }
        return zip(rows, rows.map(queueSigner.verdict))
            .count { e, v in v != .accepted || (e.sendAfter.map { now >= $0 } ?? true) }
    }
    /// Re-signs the row for its new draft, but only a row the signer accepts: an unsigned row must
    /// not become sendable through this.
    public func setOutboxDraftId(id: String, draftId: String) async throws {
        let signer = queueSigner
        try await dbWriter.write { db in
            guard var e = try OutboxEntry.fetchOne(db, key: id), signer.accepts(e) else {
                try db.execute(sql: "UPDATE send_outbox SET draftId = ? WHERE id = ?", arguments: [draftId, id])
                return
            }
            e.draftId = draftId
            e.mac = signer.mac(for: e)
            try e.update(db)
        }
    }
    public func setOutboxStatus(id: String, status: String, attempts: Int, lastError: String?) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE send_outbox SET status = ?, attempts = ?, lastError = ? WHERE id = ?",
                           arguments: [status, attempts, lastError, id])
        }
    }
    /// Record a failed send attempt: mark 'failed', bump attempts, stash the error, and stamp the attempt
    /// time so the flusher can back off before the next auto-retry.
    public func recordOutboxFailure(id: String, attempts: Int, lastError: String?, at: Date) async throws {
        queueSigner.abortSend(id)
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE send_outbox SET status = 'failed', attempts = ?, lastError = ?, lastAttemptAt = ? WHERE id = ?",
                           arguments: [attempts, lastError, at, id])
        }
    }
    /// The send finished: the row leaves the ledger and stops being in flight in the same write,
    /// after the delete (`QueueSigner.finishSend`), so it cannot be put back and sent again and an
    /// Undo after this answers false.
    ///
    /// Saved at once, not at the end of a batch: until the revocation is stored, a copy of the row put
    /// back before the next launch could send it again.
    public func deleteOutboxEntry(id: String) async throws {
        let signer = queueSigner
        defer { signer.persist() }
        try await dbWriter.write { db in
            _ = try OutboxEntry.deleteOne(db, key: id)
            signer.finishSend(id)
        }
    }

    /// Atomically claim a row for sending. Returns true iff THIS call flipped it queued/failed -> sending
    /// (SQLite's single writer serializes concurrent claims, so exactly one flush wins a given row).
    ///
    /// The claim is also recorded in memory (`QueueSigner.beginSend`), inside the same write, so
    /// an Undo (whose check runs inside its own write) sees it with no gap between the two.
    ///
    /// The row is fetched again inside the write and must be one the signer accepts (signed and
    /// live) and not in flight (`QueueSigner.beginSend`), so a row Undo took back, or a program put
    /// in, is never claimed.
    ///
    /// A write that fails after this call marked the row takes the mark back, so the row stays
    /// undoable rather than refusing Undo and going out later.
    public func claimOutboxForSending(id: String) async throws -> Bool {
        let signer = queueSigner
        let marked = Mutex(false)
        do {
            return try await dbWriter.write { db in
                guard let row = try OutboxEntry.fetchOne(db, key: id), row.status != "sending",
                      signer.beginSend(row) else { return false }
                marked.withLock { $0 = true }
                try db.execute(sql: "UPDATE send_outbox SET status = 'sending' WHERE id = ?", arguments: [id])
                return true
            }
        } catch {
            if marked.withLock({ $0 }) { signer.abortSend(id) }
            throw error
        }
    }
    /// Atomically take a row back before it is sent (GRE-200 Undo Send). Returns true iff THIS call
    /// removed it, which is false once a flush has claimed it for sending.
    ///
    /// The DELETE carries the `status <> 'sending'` test itself rather than reading and then deleting:
    /// undo races the flush by construction (the user presses Undo as the hold expires), and a
    /// read-then-delete would happily remove the row of a send already on the wire, leaving the user
    /// told it was undone while Gmail delivers it.
    ///
    /// "Already claimed" means claimed by THIS process (`QueueSigner.isInFlight`), not a
    /// 'sending' status: a program can write that status to keep the row, and its id, alive. Any
    /// other row with the id is deleted whatever its status, and the id leaves the ledger, so a
    /// saved copy put back later is refused: an Undo keeps the Gmail draft, and without this the
    /// copy would send it.
    ///
    /// The decision is the ledger's, taken inside the write so it is serialized with a claim on the
    /// single writer (`QueueSigner.takeBack`): true only when the id was live and not in flight, and
    /// then it is revoked in the same step. The row is deleted as cleanup; a delete that fails after
    /// the revocation is still an undo, since the row can no longer be sent. An id already used
    /// (sent, or undone before) answers false.
    ///
    /// A row that was already 'sending' when this store opened is refused until
    /// `resetSendingOutboxRows` runs (fix round L9): a crash may have left it on its way to Gmail.
    ///
    /// The revocation is saved before this returns (L6). If that save fails it is kept, logged, and
    /// saved with the next change or at quit (`prepareQueueForQuit`).
    public func claimOutboxForUndo(id: String) async throws -> Bool {
        let signer = queueSigner
        guard !strandedSending.withLock({ $0.contains(id) }) else { return false }
        if signer.mode == .unprotected {
            // No ledger: the database answers (security review of the fix round, 4). Undone only
            // when this call deleted the row and no send has it.
            return try await dbWriter.write { db in
                guard !signer.isInFlight(id) else { return false }
                try db.execute(sql: "DELETE FROM send_outbox WHERE id = ? AND status <> 'sending'", arguments: [id])
                return db.changesCount == 1
            }
        }
        // The stored generation first (third review): a stale copy that has not written since must
        // not take back, and delete, a row the other copy holds. Unreadable: Undo still runs.
        _ = signer.checkStoredGeneration()
        let undone = try await dbWriter.write { db in
            let outcome = signer.takeBack(id)
            if outcome == .anotherCopy { throw QueueLedgerError.anotherCopy }
            // A stand-in launch cannot take back a row whose id only the real ledger holds (one from
            // an earlier launch): the row stays, and Undo is not reported done.
            if outcome == .notLive, signer.holdsRealLedger { return false }
            if outcome != .inFlight {
                try? db.execute(sql: "DELETE FROM send_outbox WHERE id = ?", arguments: [id])
            }
            return outcome == .revoked
        }
        // Not stored (a failed save): the revocation stays in this process, which refuses the id, and
        // is retried with the next save and at quit (`prepareQueueForQuit`). The Undo stands: the row
        // is gone and its id is revoked here.
        if undone, !signer.persist() {
            QueueSigner.log.error("queue undo saved in memory only; retried at the next save")
        }
        return undone
    }

    /// Drop a row's Undo Send hold, so the next flush may send it. An explicit Retry or a quit means
    /// the user is done waiting.
    /// The hold is signed, so the row is signed again without it; a row the signer does not
    /// accept is left as it is (still refused).
    public func clearOutboxHold(id: String) async throws {
        let signer = queueSigner
        try await dbWriter.write { db in
            guard var e = try OutboxEntry.fetchOne(db, key: id), signer.accepts(e), e.sendAfter != nil else { return }
            e.sendAfter = nil
            e.mac = signer.mac(for: e)
            try e.update(db)
        }
    }

    /// `resetSendingOutboxRows`, at most once in this store's life (review 3-compose-send #5). The app
    /// opens one store per process, so this is once per launch: a mailbox window closed and reopened
    /// builds a new session on the same store while the old one's flush may still be inside
    /// `drafts.send` for a row it claimed, and resetting that row let the new session send it again.
    /// Returns whether this call was the one that ran.
    @discardableResult
    public func resetSendingOutboxRowsOnce() async throws -> Bool {
        let first = sendingRowsReset.withLock { done in
            defer { done = true }
            return !done
        }
        guard first else { return false }
        try await resetSendingOutboxRows()
        return true
    }

    /// Recover rows stranded in 'sending' by a crash mid-send: reset them to 'queued' so the next flush
    /// retries (idempotent — an already-sent draft 404s). Call ONLY when no flush is in flight.
    public func resetSendingOutboxRows() async throws {
        queueSigner.abortAllSends()
        strandedSending.withLock { $0 = [] }
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE send_outbox SET status = 'queued' WHERE status = 'sending'")
        }
    }
}

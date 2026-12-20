import Foundation
import GRDB

extension MailStore {
    public func insertOutbox(_ e: OutboxEntry) async throws {
        try await dbWriter.write { db in try e.insert(db) }
    }
    /// Scoped to an account (GRE-205). This is the queue a sender drains, so unqualified it hands
    /// one account's outgoing mail to another account's credentials — a message composed in mailbox
    /// B sent from mailbox A, which the recipient sees and the sender does not. Defaulted, so every
    /// existing caller is unchanged while there is one account.
    public func outboxEntries(accountId: String = Account.migratedID) async throws -> [OutboxEntry] {
        try await dbWriter.read { db in
            try OutboxEntry.filter(Column("accountId") == accountId)
                .order(Column("createdAt")).fetchAll(db)
        }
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
    public func outboxCount(accounts: Set<String>, now: Date = Date()) async throws -> Int {
        try await dbWriter.read { db in
            try OutboxEntry.filter(accounts.contains(Column("accountId"))).fetchAll(db)
                .count { $0.sendAfter.map { now >= $0 } ?? true }
        }
    }
    public func setOutboxDraftId(id: String, draftId: String) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE send_outbox SET draftId = ? WHERE id = ?", arguments: [draftId, id])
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
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE send_outbox SET status = 'failed', attempts = ?, lastError = ?, lastAttemptAt = ? WHERE id = ?",
                           arguments: [attempts, lastError, at, id])
        }
    }
    public func deleteOutboxEntry(id: String) async throws {
        try await dbWriter.write { db in _ = try OutboxEntry.deleteOne(db, key: id) }
    }

    /// Atomically claim a row for sending. Returns true iff THIS call flipped it queued/failed -> sending
    /// (SQLite's single writer serializes concurrent claims, so exactly one flush wins a given row).
    public func claimOutboxForSending(id: String) async throws -> Bool {
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE send_outbox SET status = 'sending' WHERE id = ? AND status <> 'sending'", arguments: [id])
            return db.changesCount == 1
        }
    }
    /// Atomically take a row back before it is sent (GRE-200 Undo Send). Returns true iff THIS call
    /// removed it, which is false once a flush has claimed it for sending.
    ///
    /// The DELETE carries the `status <> 'sending'` test itself rather than reading and then deleting:
    /// undo races the flush by construction (the user presses Undo as the hold expires), and a
    /// read-then-delete would happily remove the row of a send already on the wire, leaving the user
    /// told it was undone while Gmail delivers it.
    public func claimOutboxForUndo(id: String) async throws -> Bool {
        try await dbWriter.write { db in
            try db.execute(sql: "DELETE FROM send_outbox WHERE id = ? AND status <> 'sending'", arguments: [id])
            return db.changesCount == 1
        }
    }

    /// Drop a row's Undo Send hold, so the next flush may send it. An explicit Retry or a quit means
    /// the user is done waiting.
    public func clearOutboxHold(id: String) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE send_outbox SET sendAfter = NULL WHERE id = ?", arguments: [id])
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
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE send_outbox SET status = 'queued' WHERE status = 'sending'")
        }
    }
}

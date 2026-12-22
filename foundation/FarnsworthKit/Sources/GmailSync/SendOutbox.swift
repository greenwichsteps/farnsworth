import Foundation
import Compose
import GmailAPI
import MailStore

public struct SendOutbox: Sendable {
    private let api: any GmailAPIClient
    /// Which account's queue this drains, and whose credentials `api` carries (GRE-205). The pairing
    /// is the whole contract: unscoped, one account's work would be sends through another
    /// account's Gmail, which the user sees as mail acting on the wrong mailbox.
    private let accountId: String
    private let store: MailStore
    private let builder: MIMEBuilder

    public init(api: any GmailAPIClient, store: MailStore, builder: MIMEBuilder = MIMEBuilder(),
                accountId: String = Account.migratedID) {
        self.accountId = accountId
        self.api = api; self.store = store; self.builder = builder
    }

    /// A permanently-failing send (invalid recipient, etc.) stops AUTO-retrying after this many attempts
    /// (transport and 5xx failures never reach it: `attempts(after:_:)`);
    /// it stays in the Outbox as 'failed' and only a manual Retry revives it. Prevents forever-churn.
    public static let maxAutoAttempts = 6
    /// Exponential backoff between auto-retries of a failed row, capped at 5 minutes.
    public static func retryDelay(afterAttempts n: Int) -> TimeInterval { min(pow(2.0, Double(n)), 300.0) }

    /// createDraft-first, then insert the row: an offline `createDraft` throw strands nothing (the
    /// message stays in the open compose window) instead of leaving a misleading draftId==nil row.
    public func enqueueContent(to: [String], cc: [String] = [], bcc: [String] = [], subject: String,
                               text: String? = nil, html: String? = nil, attachments: [OutgoingAttachment] = [],
                               inReplyTo: String? = nil, references: [String] = [], threadId: String? = nil,
                               toSummary: String, sendAfter: Date? = nil,
                               from: String? = nil) async throws -> String {
        let id = UUID().uuidString
        let raw = builder.build(OutgoingMessage(to: to, cc: cc, bcc: bcc, subject: subject, text: text, html: html,
                                                attachments: attachments, inReplyTo: inReplyTo,
                                                references: references, from: from)).base64URLEncodedString()
        let draft = try await api.createDraft(raw, threadId: threadId)   // throws offline -> no row inserted (message stays in the open compose window)
        // Stamped with THIS sender's account (GRE-205). `send_outbox.accountId` is NOT NULL with a
        // DEFAULT and no foreign key, so an unstamped row inserts silently under the migrated
        // account — where this sender's own scoped `flush` would never see it and the MIGRATED
        // sender's would, sending a message composed in one mailbox through another's credentials.
        // That is the bug this type was just scoped to prevent, coming back through a different door.
        try await store.insertOutbox(OutboxEntry(id: id, draftId: draft.draftId, threadId: threadId, toSummary: toSummary,
                                                 subject: subject, status: "queued", attempts: 0, lastError: nil,
                                                 createdAt: Date(), sendAfter: sendAfter, accountId: accountId))
        return id
    }

    public func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String,
                                     sendAfter: Date? = nil) async throws -> String {
        let id = UUID().uuidString
        try await store.insertOutbox(OutboxEntry(id: id, draftId: draftId, threadId: threadId, toSummary: toSummary,
                                                 subject: subject, status: "queued", attempts: 0, lastError: nil,
                                                 createdAt: Date(), sendAfter: sendAfter, accountId: accountId))
        return id
    }

    /// Take a message back during its Undo Send window.
    ///
    /// Unlike `cancel`, the Gmail DRAFT is KEPT. Undo means "not yet", not "throw it away": the
    /// message lands in Drafts, where it can be reopened and edited. `cancel` is the Outbox pane's
    /// destructive action and still deletes the draft.
    ///
    /// Returns false when the send already went, which is the answer the caller must report rather
    /// than swallow: telling the user a sent message was undone is worse than telling them it was too
    /// late.
    public func undo(id: String) async -> Bool {
        await undoOutcome(id: id) == .undone
    }

    public enum UndoOutcome: Equatable, Sendable {
        case undone
        /// The send already went (or is going).
        case tooLate
        /// Not taken back, and NOT sent by this copy: the row is still queued.
        case refused(anotherCopy: Bool)
    }

    /// A refusal is not "too late" (final review of signed-queue-3, I2): the row is still queued, and
    /// with another copy open that copy may still send it, so the caller must say so.
    public func undoOutcome(id: String) async -> UndoOutcome {
        do { return try await store.claimOutboxForUndo(id: id) ? .undone : .tooLate }
        catch QueueLedgerError.anotherCopy { return .refused(anotherCopy: true) }
        catch { return .refused(anotherCopy: false) }
    }

    public func cancelOutcome(id: String) async -> UndoOutcome {
        // Scoped for the same reason, and the consequence here is worse: unqualified, `e` was nil
        // for a non-migrated account, so the Gmail draft was never deleted while the row still
        // vanished from the pane. The user cancels; the message stays in Drafts forever.
        // The lookup stays on VERIFIED rows: the draft it names is deleted below, and an unverified
        // row's draft id is writable by other programs. A copy that found another writer verifies
        // nothing, so an empty lookup there is a refusal, not "nothing to cancel".
        guard let e = try? await store.outboxEntries(accountId: accountId).first(where: { $0.id == id }) else {
            // Done only when the row is really gone; one still queued (or a queue that cannot be
            // read) is a refusal (security review of e85dfd7a).
            guard let all = try? await store.outboxListing(accountId: accountId) else { return .refused(anotherCopy: false) }
            if store.queueHasAnotherWriter { return .refused(anotherCopy: true) }
            if all.contains(where: { $0.entry.id == id }) { return .refused(anotherCopy: false) }
            // Gone from the table: the ledger still decides (security review of afab556c), so a row
            // taken away and put back later is not sent. A live id is revoked (undone); an id
            // already used or never queued is too late.
            return await undoOutcome(id: id)
        }
        // Taken back atomically, as Undo is (review 3-compose-send #8): a row a flush has already
        // claimed is on its way to Gmail, so it is left alone rather than deleted mid-send, which
        // could leave the message sent while the row vanished as if canceled.
        switch await undoOutcome(id: id) {
        case .undone: break
        case let other: return other
        }
        if let d = e.draftId { try? await api.deleteDraft(id: d) }
        return .undone
    }

    /// `ignoringHolds` sends everything queued regardless of its Undo Send window.
    ///
    /// It exists for QUIT. The hold is client-side, so the wake-up task that normally sends a held row
    /// dies with the process; without this, pressing Send and then Cmd-Q within the window left the
    /// message unsent, in Drafts, with nothing on screen saying so, until the next launch. That is the
    /// failure GRE-297 was built to remove, and the hold reintroduced it for the first few seconds of
    /// every send (review C1). It does NOT bypass the retry backoff, which is a different question.
    public func flush(now: Date = Date(), ignoringHolds: Bool = false) async {
        let entries = (try? await store.outboxEntries(accountId: accountId)) ?? []
        for e in entries where e.status != "sending" {
            // A cancelled flush STOPS. The case it was written for was the quit deadline, which
            // cancelled this task (it leaves it behind since 2026-12-19, `QuitWork`): `URLSession` honours that by throwing, and the catch below
            // would record a permanent-looking failure on every remaining row, leaving a screenful of
            // red in the Outbox at the next launch (review N5).
            //
            // It applies to any cancelled caller, which is wider than that and deliberately so. The
            // other reachable one is `syncNow` inside the `.task`-owned `SyncScheduler` loop when the
            // window tears down. Stopping there is right for the same reason: the rows not reached
            // are untouched and still queued, and the next flush takes them (review NN3).
            if Task.isCancelled { return }
            guard let draftId = e.draftId else { continue }   // interrupted enqueue; leave for cancel
            if !ignoringHolds, let hold = e.sendAfter, now < hold { continue }   // inside its Undo Send window (GRE-200)
            if e.status == "failed" && !shouldAutoRetry(e, now: now) { continue }   // capped, or still backing off
            guard (try? await store.claimOutboxForSending(id: e.id)) == true else { continue }  // another flush owns it
            do {
                _ = try await api.sendDraft(id: draftId)
                try? await store.deleteOutboxEntry(id: e.id)
            } catch let err as GmailError {
                if case .http(let status, _) = err, status == 404 {
                    try? await store.deleteOutboxEntry(id: e.id)   // draft consumed => already sent
                } else {
                    try? await store.recordOutboxFailure(id: e.id, attempts: attempts(after: e, err.isRetryable),
                                                         lastError: "\(err)", at: now)
                }
            } catch {
                try? await store.recordOutboxFailure(id: e.id, attempts: attempts(after: e, error is URLError),
                                                     lastError: error.localizedDescription, at: now)
            }
        }
    }

    /// The attempt count after a failure. A failure that says nothing about the message (no network, a
    /// timeout, Gmail's 5xx or 429) still grows the backoff but never reaches the cap (review
    /// 3-compose-send #4): the cap is for sends Gmail REFUSES, and counting an outage of a couple of
    /// minutes against it left the message stuck as failed once the network came back.
    private func attempts(after e: OutboxEntry, _ transient: Bool) -> Int {
        transient ? min(e.attempts + 1, Self.maxAutoAttempts - 1) : e.attempts + 1
    }

    /// A 'failed' row is auto-retried only if it is under the attempt cap AND its backoff window has elapsed.
    /// A manual `retry` re-queues the row (status -> 'queued'), so it bypasses both and forces one attempt.
    private func shouldAutoRetry(_ e: OutboxEntry, now: Date) -> Bool {
        guard e.attempts < Self.maxAutoAttempts else { return false }
        guard let last = e.lastAttemptAt else { return true }
        return now >= last.addingTimeInterval(Self.retryDelay(afterAttempts: e.attempts))
    }

    /// A manual Retry forces one attempt: it bypasses the attempt cap, the backoff, AND any Undo Send
    /// hold. Leaving the hold in place made Retry on a held row do nothing and say nothing.
    public func retry(id: String) async {
        // Scoped, like `flush` (GRE-205). Unqualified this read only ever saw the MIGRATED
        // account's queue, so for any other account `e` was nil, the row was never requeued, and the
        // flush below skipped it as a failed row past its attempt cap — manual Retry permanently
        // dead and silent, which is the one case Retry exists for.
        if let e = try? await store.outboxEntries(accountId: accountId).first(where: { $0.id == id }) {
            try? await store.setOutboxStatus(id: id, status: "queued", attempts: e.attempts, lastError: nil)
        }
        try? await store.clearOutboxHold(id: id)
        await flush()
    }

    public func cancel(id: String) async {
        _ = await cancelOutcome(id: id)
    }

    /// What Open Draft found for a row that waits for the user's OK.
    public enum DraftOpening: Equatable, Sendable {
        /// The draft's message, read again from Gmail into the store: compose may open it.
        case ready(messageID: String)
        /// Gmail has no such draft: only Discard is left.
        case gone
        /// Gmail could not be asked (offline, say): try again later.
        case unavailable
    }

    /// Open Draft, on a row that waits for the user's OK (security review of the fix round, 1). The
    /// row's own `toSummary` and `subject` are writable by any program, so nothing is approved from
    /// them: the draft the row names is read from GMAIL (its message id, headers and body), over
    /// whatever the local tables hold, so compose shows what would really be sent. Sends nothing.
    public func prepareToOpenDraft(id: String, inlineImageDirectory: URL) async -> DraftOpening {
        guard let row = try? await store.outboxListing(accountId: accountId).first(where: { $0.entry.id == id })?.entry,
              let draftId = row.draftId
        else { return .gone }
        let messageID: String
        do {
            guard let m = try await api.draftMessageID(id: draftId) else { return .gone }
            messageID = m
        } catch GmailError.http(let status, _) where status == 404 {
            return .gone
        } catch {
            return .unavailable
        }
        do {
            // Exactly this message, and only as Gmail returned it: fail closed otherwise (second review).
            switch try await SyncEngine(api: api, store: store, accountId: accountId).ingestExactly(id: messageID) {
            case .returned: break
            case .gone: return .gone
            case .missing: return .unavailable
            }
            try await BodyFetcher(api: api, store: store, inlineImageDirectory: inlineImageDirectory,
                                  accountId: accountId).fetchBody(messageID: messageID)
        } catch GmailError.http(let status, _) where status == 404 {
            return .gone
        } catch {
            return .unavailable
        }
        return .ready(messageID: messageID)
    }

    /// Discard, chosen in the Outbox on a row that waits for the user's OK: the row goes, the Gmail
    /// draft stays in Drafts (unlike `cancel`, which deletes it). False when the store refused it
    /// (its revocation could not be stored, or another copy is open): the row stays.
    @discardableResult
    public func discard(id: String) async -> Bool {
        (try? await store.discardOutboxEntry(id: id)) != nil
    }

    /// This sender's queue. It returned every account's before, which contradicted the account this
    /// type now carries.
    public func entries() async throws -> [OutboxEntry] {
        try await store.outboxEntries(accountId: accountId)
    }
}

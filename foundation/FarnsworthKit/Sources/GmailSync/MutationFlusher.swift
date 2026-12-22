import Foundation
import GmailAPI
import MailStore

/// A queued mutation Gmail refused for good, after the store has undone it locally.
///
/// The permanent/transient split already existed inside `flush` (`GmailError.isRetryable`) and was
/// invisible outside it: a rejected change was reverted and dropped in silence, so the user watched
/// their own archive undo itself with nothing said (GRE-415). This is the half of that taxonomy a
/// caller can act on. A RETRYABLE failure is deliberately never reported: it is still queued and
/// will be attempted again, so there is nothing to tell anyone yet.
public struct RejectedMutation: Sendable {
    /// Which endpoint the entry was dispatched to. Mirrors `flush`'s own switch, where anything that
    /// is not a trash or untrash entry is a `messages.modify`, so the two cannot describe the queue
    /// differently.
    public enum Kind: Sendable, Equatable { case labels, trash, untrash }

    public let messageID: String
    public let kind: Kind
    /// What the local change added and removed, which is exactly what the revert put back.
    public let addedLabelIDs: [String]
    public let removedLabelIDs: [String]
    /// Gmail's own explanation where the body carried one, via `GmailError.errorDescription`, rather
    /// than Foundation's generic "The operation couldn't be completed."
    public let reason: String

    init(_ m: PendingMutation, reason: String) {
        self.messageID = m.messageId
        self.kind = switch m.operation {
        case "trash": .trash
        case "untrash": .untrash
        default: .labels
        }
        self.addedLabelIDs = m.addLabelIDs
        self.removedLabelIDs = m.removeLabelIDs
        self.reason = reason
    }
}

public struct MutationFlusher: Sendable {
    private let api: any GmailAPIClient
    /// Which account's queue this drains, and whose credentials `api` carries (GRE-205). The pairing
    /// is the whole contract: unscoped, one account's work would be drains and sends to Gmail through another
    /// account's Gmail, which the user sees as mail acting on the wrong mailbox.
    private let accountId: String
    private let store: MailStore

    public init(api: any GmailAPIClient, store: MailStore, accountId: String = Account.migratedID) {
        self.api = api; self.store = store; self.accountId = accountId
    }

    /// Exponential backoff for a retryable-failing mutation: 2^attempts seconds, capped at 5 min. No
    /// hard attempt cap — unlike the send outbox (which has a manual Retry UI), a triage mutation has no
    /// user affordance, so it keeps retrying (spaced out) until the API recovers rather than giving up.
    public static func retryDelay(afterAttempts n: Int) -> TimeInterval { min(pow(2.0, Double(n)), 300.0) }

    /// Drain the queue, and RETURN whatever Gmail refused for good, in queue order.
    ///
    /// Returned rather than reported through a callback, because every caller here is already awaiting
    /// the flush and a return value needs no `@Sendable` closure to cross an actor. The cost is one
    /// edge: a store write that throws (`deleteMutation`, `recordMutationFailure`) still aborts the
    /// flush, and abandons the report with it, so a rejection already reverted on this pass goes
    /// unmentioned. That is SQLite refusing to write, which is a larger problem than the one this
    /// reports, and the callback form would buy an accurate account of a mailbox whose database has
    /// stopped working. `@discardableResult` for the tests that assert only on the queue; both real
    /// callers, the app's `LiveFlush` and the CLI, read it.
    ///
    /// One batch for the queue's ledger (`MailStore.queueBatch`): the entries it removes are saved to
    /// the keychain once, at the end, not once each.
    @discardableResult
    public func flush(now: Date = Date()) async throws -> [RejectedMutation] {
        try await store.queueBatch { try await flushQueue(now: now) }
    }

    private func flushQueue(now: Date) async throws -> [RejectedMutation] {
        var rejected: [RejectedMutation] = []
        let queue = try await store.pendingMutations(accountId: accountId)
        // Messages with an entry still queued after this pass looked at it: one skipped inside its
        // backoff window, or one that just failed transiently. Every LATER entry for such a message is
        // held back too, so one message's changes reach Gmail in queue order. Without this, Undo of a
        // trash that failed for a moment went out first as a no-op `untrash`, and the trash landed after
        // it: the mail sat in Gmail's Trash while Farnsworth showed it restored (review 2-actions-undo
        // #1). The queue is this account's only, so the bare message id is enough here.
        var held: Set<String> = []
        var i = 0
        while i < queue.count {
            let m = queue[i]
            if held.contains(m.messageId) { i += 1; continue }   // an earlier change to it is still queued
            if !shouldAttempt(m, now: now) {                      // still inside its backoff window
                held.insert(m.messageId); i += 1; continue
            }
            // A run of ADJACENT entries making the same label change goes as one `batchModify` (GRE-534):
            // archiving 30 three-message threads was 90 sequential round trips. Adjacent only, so queue
            // order holds and an opposing change is never moved past the one it undoes; an entry in its
            // backoff window, or one for a held message, ends the run too, as it is not attempted now.
            var run = [m]
            if Self.batchable(m) {
                var j = i + 1
                while j < queue.count, run.count < Self.batchLimit, Self.batchable(queue[j]),
                      Self.sameChange(queue[j], m), !held.contains(queue[j].messageId),
                      shouldAttempt(queue[j], now: now) {
                    run.append(queue[j]); j += 1
                }
            }
            if run.count > 1 {
                held.formUnion(try await flushBatch(run, now: now, rejected: &rejected))
            } else if try await !flushOne(m, now: now, rejected: &rejected) {
                held.insert(m.messageId)
            }
            i += run.count
        }
        return rejected
    }

    /// Gmail's `batchModify` limit.
    static let batchLimit = 1_000

    /// Only `messages.modify` entries batch, named outright so an operation added later does not fall
    /// into a batch by default; trash and untrash are their own endpoints.
    private static func batchable(_ m: PendingMutation) -> Bool { m.operation == "modify" }

    private static func sameChange(_ a: PendingMutation, _ b: PendingMutation) -> Bool {
        a.addLabelIDs.sorted() == b.addLabelIDs.sorted() && a.removeLabelIDs.sorted() == b.removeLabelIDs.sorted()
    }

    /// One call for the run. A refusal of the REQUEST (an invalid label id) fails the whole batch, so a
    /// PERMANENT refusal is retried one message at a time: only the message Gmail refuses is reverted and
    /// reported, exactly as before batching. A RETRYABLE failure keeps every entry queued and backing off,
    /// without per-message calls to a Gmail that cannot be reached.
    ///
    /// A message that no longer exists is NOT a refusal here. Gmail answers 204, applies the change to the
    /// rest and skips it silently (live probe, 2026-11-03), where `modify` on its own answers 404 and the
    /// change was reverted and reported. So inside a batch such a message is dequeued with no report and
    /// no revert; the next sync removes it from the store, so there is nothing left to put back.
    ///
    /// Returns the ids of the messages whose entries are still queued, for `flush` to hold back.
    private func flushBatch(_ run: [PendingMutation], now: Date,
                            rejected: inout [RejectedMutation]) async throws -> Set<String> {
        do {
            try await api.batchModifyMessages(ids: run.map(\.messageId), addLabelIds: run[0].addLabelIDs,
                                              removeLabelIds: run[0].removeLabelIDs)
            for m in run { try await store.deleteMutation(id: m.id) }
            store.noteFlushed(run.map(\.messageId), accountId: accountId)
            return []
        } catch let e as GmailError where !e.isRetryable {
            var stillQueued: Set<String> = []
            for m in run where try await !flushOne(m, now: now, rejected: &rejected) { stillQueued.insert(m.messageId) }
            return stillQueued
        } catch {
            for m in run { try await store.recordMutationFailure(id: m.id, attempts: m.attempts + 1, lastAttemptAt: now) }
            return Set(run.map(\.messageId))
        }
    }

    /// One entry, by its own endpoint: what `flush` did for every entry before batching.
    ///
    /// Returns false when the entry is still queued (a retryable failure), for `flush` to hold back.
    @discardableResult
    private func flushOne(_ m: PendingMutation, now: Date, rejected: inout [RejectedMutation]) async throws -> Bool {
        do {
            switch m.operation {
            case "trash":   try await api.trashMessage(id: m.messageId)
            case "untrash":
                try await api.untrashMessage(id: m.messageId)
                // Gmail's `messages.untrash` removes TRASH and does NOT put INBOX back. Verified
                // against the live account on 2026-09-22 after the founder reported a restored
                // message vanishing: Gmail returned it with NO labels at all, reachable only
                // through All Mail. The store adds INBOX optimistically, and without this the
                // authoritative re-ingest correctly takes it away again, so Put Back stranded the
                // message with no folder. That is the same failure `notSpam` documents for
                // removing SPAM alone, and it gets the same answer.
                //
                // Empty for a DRAFT, which never had INBOX and belongs in Drafts (GRE-481), so
                // this reads the queued value rather than deciding again.
                if !m.addLabelIDs.isEmpty {
                    try await api.modifyMessage(id: m.messageId,
                                                addLabelIds: m.addLabelIDs, removeLabelIds: [])
                }
            default:        try await api.modifyMessage(id: m.messageId, addLabelIds: m.addLabelIDs, removeLabelIds: m.removeLabelIDs)
            }
            try await store.deleteMutation(id: m.id)
            // The next delta fetches it again: a change made elsewhere while this was queued was
            // skipped, and Gmail writes no history for a change that was a no-op there (`FlushJournal`).
            store.noteFlushed([m.messageId], accountId: m.accountId)
            return true
        } catch let e as GmailError where !e.isRetryable {
            // permanent failure: undo the local change, drop the queue entry.
            //
            // The revert is best-effort; the DELETE is not, and the order matters. A throw here
            // would skip `deleteMutation` AND skip `recordMutationFailure` (a sibling catch does
            // not catch its sibling's throws), leaving the entry with no attempts bump and no
            // `lastAttemptAt`. `shouldAttempt` then returns true forever and every later flush
            // aborts on this same row, so nothing behind it ever reaches Gmail again. A local
            // revert that cannot be applied is worth losing; the queue is not (review C1).
            // The row's OWN account (GRE-205 Task 2), not the flusher's: `PendingMutation.accountId`
            // is authoritative for which account this mutation belongs to, and reverting through
            // the scoped form means a colliding bare id in another account cannot absorb the undo.
            try? await store.revertLabelChange(messageID: m.messageId, accountId: m.accountId,
                                               add: m.addLabelIDs, remove: m.removeLabelIDs)
            // Recorded whether or not the revert above applied. A rejection whose labels have
            // since been deleted leaves nothing to restore, and the user still watched the
            // action come back; telling them only in the cases we could tidy up would be a
            // report of our own bookkeeping rather than of what happened to their mail.
            rejected.append(RejectedMutation(m, reason: e.localizedDescription))
            try await store.deleteMutation(id: m.id)
            store.noteFlushed([m.messageId], accountId: m.accountId)
            return true
        } catch {
            // retryable (network / 429 / 5xx): keep it, back off before the next attempt.
            try await store.recordMutationFailure(id: m.id, attempts: m.attempts + 1, lastAttemptAt: now)
            return false
        }
    }

    private func shouldAttempt(_ m: PendingMutation, now: Date) -> Bool {
        guard let last = m.lastAttemptAt else { return true }   // never tried -> attempt now
        return now >= last.addingTimeInterval(Self.retryDelay(afterAttempts: m.attempts))
    }
}

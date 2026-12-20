import Foundation
import MailStore

/// Downloads each account's older mail after its Phase 1 (progressive sync, 2026-09-25), one account
/// at a time, forever until cancelled.
///
/// **Outside `MailboxCoordinator.syncNow`'s guard on purpose**: a pass runs for minutes to hours, and
/// holding that guard would stop deltas, triage flushes and the outbox for as long. Writes serialize
/// on SQLite's single writer, and `ingest` is idempotent, so a delta and a pass on the same message
/// are safe in either order.
///
/// **Owned by a view `.task`** (`RootView`), the GRE-284-A lesson: `onDisappear` is not guaranteed on
/// window close, and a loop that outlives its window keeps spending Gmail quota.
@MainActor
public final class BackfillLoop {
    static let idle: Duration = .seconds(60)
    static let afterIncomplete: Duration = .seconds(60)
    static let firstFailure: Duration = .seconds(60)
    static let maxFailure: Duration = .seconds(900)
    /// Zero-progress passes in a row before an account is left alone until the next launch. An id
    /// Gmail lists but never serves would otherwise be retried every minute for ever.
    static let stallLimit = 3

    private let store: MailStore
    private let backfill: any Backfilling
    private let sleep: @Sendable (Duration) async -> Void
    private let onProgress: @MainActor (String, BackfillProgress?) -> Void
    /// The account a progress tick may still write for. Ticks hop to the main actor separately, so a
    /// late one could otherwise re-add progress for an account that has just completed or failed.
    private var current: String?
    /// Zero-progress passes in a row, per account.
    private var stalls: [String: Int] = [:]
    /// Accounts left alone until the next launch because they made no progress for `stallLimit`
    /// passes in a row. A completed account is deliberately NOT added here (review Finding 1): a
    /// completed pass stamps `backfillCompletedAt`, which already drops it from
    /// `accountsNeedingBackfill` on its own, and if a later delta clears that stamp again (missing
    /// ids, or the `historyTooOld` fallback), this loop must pick the account back up rather than
    /// having remembered it here as permanently done.
    private var stalled: Set<String> = []
    /// Accounts whose pass THREW this round, so a persistently failing one (an expired or revoked
    /// token -- the spec names the 7-day expiry) cannot starve every account behind it (review
    /// Finding 2). Cleared, with the shared backoff doubled, once a full round finds nothing else
    /// to do.
    private var failedThisRound: Set<String> = []
    /// Accounts whose download the sidebar has been told about, before any count exists.
    private var announced: Set<String> = []

    public init(store: MailStore, backfill: any Backfilling,
                sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                onProgress: @escaping @MainActor (String, BackfillProgress?) -> Void) {
        self.store = store; self.backfill = backfill; self.sleep = sleep; self.onProgress = onProgress
    }

    public func run() async {
        var failureDelay = Self.firstFailure
        while !Task.isCancelled {
            let pending = ((try? await store.accountsNeedingBackfill()) ?? [])
                .filter { !stalled.contains($0) && !failedThisRound.contains($0) }
            guard let id = pending.first else {
                if failedThisRound.isEmpty {
                    await sleep(Self.idle)
                } else {
                    await sleep(failureDelay)
                    failureDelay = min(failureDelay * 2, Self.maxFailure)
                    failedThisRound.removeAll()
                }
                continue
            }
            current = id
            // Said at once, before the pass lists the mailbox (about 2 minutes paced on a 135k one), so
            // the sidebar shows "Downloading mail…" from the start; a later pass keeps the last
            // count instead of falling back to it (2026-11-10).
            // A refresh requested after Gmail lost the history is re-checking mail already here, so it is
            // announced as "Updating mail" (founder, 2026-12-10); the pass then says when it moves on.
            let refreshing = (try? await store.syncState(accountId: id))?.backfillRefresh ?? false
            let updating = UpdatingFlag(refreshing)
            if !announced.contains(id) {
                announced.insert(id)
                onProgress(id, BackfillProgress(done: 0, total: 0, updating: refreshing))
            }
            do {
                let result = try await backfill.pass(accountId: id, onProgress: { [weak self] done, total in
                    // Read where the tick is made, so it carries the kind of work that produced it.
                    let now = updating.value
                    Task { @MainActor in
                        guard let self, self.current == id else { return }
                        self.onProgress(id, BackfillProgress(done: done, total: total, updating: now))
                    }
                }, onUpdating: { updating.value = $0 })
                failureDelay = Self.firstFailure
                switch result {
                case .complete:
                    finish(id); stalls[id] = nil
                case .incomplete(let fetched, let refused):
                    // A stall is a pass Gmail served nothing for and refused nothing in: ids it lists but
                    // never serves. A refused pass is throttling, which passes (review L3, 2026-11-11).
                    stalls[id] = fetched == 0 && refused == 0 ? stalls[id, default: 0] + 1 : 0
                    if stalls[id, default: 0] >= Self.stallLimit {
                        finish(id); stalled.insert(id)
                    } else {
                        await sleep(Self.afterIncomplete)
                    }
                }
            } catch {
                finish(id)
                if Task.isCancelled { return }
                // Move on to the next account rather than sleeping on THIS one's schedule -- sleeping
                // here is what let one bad token starve every account behind it (review Finding 2).
                failedThisRound.insert(id)
            }
        }
    }

    /// Start over for `id`, whose local copy was just reset (review, 2026-09-30): forget that it
    /// stalled or failed, so its re-download is picked up this session rather than after a relaunch,
    /// and stop a pass already running for it from reporting progress counted against the mail that
    /// is gone.
    public func forget(_ id: String) {
        stalls[id] = nil
        stalled.remove(id)
        failedThisRound.remove(id)
        if current == id { current = nil }
        onProgress(id, nil)
    }

    private func finish(_ id: String) {
        current = nil
        announced.remove(id)
        onProgress(id, nil)
    }
}

/// Whether the running pass is re-checking stored mail, shared by its two callbacks, which the engine
/// calls from its own task.
private final class UpdatingFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ value: Bool) { _value = value }
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

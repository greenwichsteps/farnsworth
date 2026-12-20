import Foundation
import GRDB

/// Where a sync got to, per account (GRE-205).
///
/// **It was a SINGLETON row keyed `id = 1`, and that was the single most load-bearing thing blocking
/// per-account sync.** `historyId` is Gmail's cursor into ONE mailbox's change log: it is meaningless
/// against another account, and `history.list` answers a foreign cursor either with a 404 (which this
/// codebase correctly treats as "resync everything") or, worse, with somebody else's changes. One row
/// for two accounts is not a limitation to work around, it is a wrong answer waiting to be asked for.
public struct SyncState: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "sync_state"
    /// The primary key now. There is one row per account and no row at all until that account has
    /// synced once, which is exactly what `incrementalDelta` tests for before running Phase 1.
    public var accountId: String
    public var historyId: String?
    public var lastFullSyncAt: Date?
    /// When the cursor last moved (`MailStore.setHistoryId`), written since 2026-12-10; nil before.
    public var lastDeltaAt: Date?
    /// When this account's background backfill finished (progressive sync, 2026-09-25). Nil means the
    /// backfill is still owed. See `MailStore.accountsNeedingBackfill`.
    public var backfillCompletedAt: Date?
    /// When the backfill was last handed back (FR-I2). Stored at microsecond precision by
    /// `MailStore.reopenBackfill`; read here to the millisecond. Writing a whole row through
    /// `setSyncState` re-encodes it to the millisecond, which is why the engine never does.
    public var backfillReopenedAt: Date?
    /// The next backfill pass re-fetches EVERY listed message, stored ones included, to correct
    /// labels the delta could not follow (FR-I3, set only after `historyTooOld`). A refresh is one
    /// sweep: `finishRefreshSweep` clears this once a refresh pass has attempted every listed id,
    /// whether or not Gmail served them all (guarded so a reopen after that pass started keeps it
    /// set). The stamp that completes a pass clears it too, on the same guard.
    public var backfillRefresh: Bool

    public init(historyId: String? = nil, lastFullSyncAt: Date? = nil, lastDeltaAt: Date? = nil,
                accountId: String = Account.migratedID, backfillCompletedAt: Date? = nil,
                backfillReopenedAt: Date? = nil, backfillRefresh: Bool = false) {
        self.accountId = accountId
        self.historyId = historyId; self.lastFullSyncAt = lastFullSyncAt; self.lastDeltaAt = lastDeltaAt
        self.backfillCompletedAt = backfillCompletedAt
        self.backfillReopenedAt = backfillReopenedAt
        self.backfillRefresh = backfillRefresh
    }
}

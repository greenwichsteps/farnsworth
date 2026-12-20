import Foundation
import GRDB
import Synchronization

/// A counter that moves whenever a committed transaction changed anything the app shows (overnight
/// perf P5). The coordinator compares it before reloading the list, the badges and the pane on a sync
/// tick: an idle tick (nothing arrived, nothing left) used to reload all three every 15 s anyway.
///
/// Kept by the WRITER, not by the write functions, so no write path can forget it: every write goes
/// through the one `dbWriter` (a pool has a single writer connection), and GRDB reports each
/// committed change to this observer. Nothing is persisted; it starts at zero with the process, and
/// only its CHANGES mean anything. No WITHOUT ROWID tables exist (SQLite's update hook does not see
/// those), and GRDB disables the truncate optimisation for observed tables, so `DELETE FROM t` counts.
///
/// `sync_state` is ignored: the history cursor and the backfill stamps describe the sync, not the
/// mail, and the cursor is written by every delta. Counting it would make every tick look changed.
/// `spotlight_change` is the Spotlight change log (GRE-578, a TEMP table): draining it changes no mail.
final class StoreChangeGeneration: TransactionObserver, @unchecked Sendable {
    /// Tables whose writes never change what the UI shows.
    static let ignoredTables: Set<String> = ["sync_state", MailStore.indexChangeTable]

    private let value = Mutex<UInt64>(0)
    /// Touched only on the writer's serial queue, inside a transaction's callbacks.
    private var dirty = false

    var current: UInt64 { value.withLock { $0 } }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        !Self.ignoredTables.contains(eventKind.tableName.lowercased())
    }

    func databaseDidChange() { markDirty() }

    func databaseDidChange(with event: DatabaseEvent) { markDirty() }

    private func markDirty() {
        dirty = true
        stopObservingDatabaseChangesUntilNextTransaction()
    }

    func databaseDidCommit(_ db: Database) {
        if dirty { value.withLock { $0 &+= 1 } }
        dirty = false
    }

    func databaseDidRollback(_ db: Database) { dirty = false }
}

extension MailStore {
    /// Moves whenever a committed write changed mail, labels, bodies, accounts or the outbox; never
    /// for a write to `sync_state` alone, a read, or a rolled-back transaction. Compare two readings:
    /// equal means nothing the UI shows can have changed in between.
    public var changeGeneration: UInt64 { changes.current }
}

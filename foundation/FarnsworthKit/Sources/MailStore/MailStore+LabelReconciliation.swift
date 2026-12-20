import Foundation
import GRDB
import Synchronization

/// What one label's reconciliation changed.
public struct LabelMembershipChange: Sendable, Equatable {
    public var added: Int
    public var removed: Int
    /// Messages left as they were because a local change is not sent yet or a sync wrote them after the
    /// listing began.
    public var skipped: Int
    public init(added: Int = 0, removed: Int = 0, skipped: Int = 0) {
        self.added = added; self.removed = removed; self.skipped = skipped
    }
}

/// Which messages a sync ingest wrote labels for, and when, per account, kept only while that account's
/// label reconciliation runs (`startLabelJournal` to `stopLabelJournal`), so it costs nothing otherwise.
///
/// Why it exists: a label's listing is taken, then applied. A delta can land in between (the backfill
/// and the new-mail check take turns per request), and its state is NEWER than the listing. Applying
/// the listing over it would undo the change, and nothing would correct it later, because that delta
/// already consumed the history. So the application leaves alone every message an ingest wrote at or
/// after the moment its listing began. A change at Gmail that no delta has consumed yet needs no
/// protection: the next delta replays it from the cursor, which Phase 1 committed before any listing.
final class LabelJournal: Sendable {
    private let entries = Mutex<[String: [String: Date]]>([:])

    func start(accountId: String) { entries.withLock { if $0[accountId] == nil { $0[accountId] = [:] } } }
    func stop(accountId: String) { entries.withLock { $0[accountId] = nil } }

    func record(_ ids: Set<String>, accountId: String, at date: Date = Date()) {
        guard !ids.isEmpty else { return }
        entries.withLock { all in
            guard all[accountId] != nil else { return }
            for id in ids { all[accountId]?[id] = date }
        }
    }

    func written(accountId: String, since date: Date) -> Set<String> {
        entries.withLock { all in
            Set((all[accountId] ?? [:]).filter { $0.value >= date }.map(\.key))
        }
    }
}

extension MailStore {
    /// Begin noting which messages a sync ingest writes labels for, for `accountId`.
    public func startLabelJournal(accountId: String) { labelJournal.start(accountId: accountId) }
    /// Stop noting, and forget what was noted.
    public func stopLabelJournal(accountId: String) { labelJournal.stop(accountId: accountId) }

    /// How many stored messages carry each label, for weighting a reconciliation's progress.
    public func labelMembershipCounts(accountId: String) async throws -> [String: Int] {
        try await dbWriter.read { db in
            var counts: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT labelId, COUNT(*) AS n FROM message_label WHERE accountId = ? GROUP BY labelId
                """, arguments: [accountId]) {
                counts[row["labelId"]] = row["n"]
            }
            return counts
        }
    }

    /// Set which stored messages carry `labelId` to exactly `listed` (every id Gmail lists under it),
    /// for ONE account, after Gmail dropped that account's history (`historyTooOld`).
    ///
    /// - Removal reaches only messages in `scope`, the ids Gmail lists at all. A stored message Gmail no
    ///   longer lists anywhere (deleted there while the history was lost) keeps what it had, as it did
    ///   under the refresh sweep this replaces: a listing is not proof of a deletion.
    /// - Messages with an un-flushed local change (`pending_mutation`) are left alone, as `ingestSynced`
    ///   leaves them: the flusher owns them, and the listing may predate the change reaching Gmail.
    /// - Messages a sync ingest wrote at or after `listedSince` are left alone too (`LabelJournal`).
    ///
    /// Set-based, in one write transaction: one read of the label's current members, then deletes and
    /// inserts of the differences only, chunked. Derived state (unread counts, badges, the split Inbox)
    /// is computed from `message_label` when read, exactly as after an ingest's label write.
    public func reconcileLabelMembership(labelId: String, listed: Set<String>, scope: Set<String>,
                                         listedSince: Date, accountId: String) async throws -> LabelMembershipChange {
        try await dbWriter.write { db in
            let pending = Set(try String.fetchAll(db, sql: """
                SELECT DISTINCT messageId FROM pending_mutation WHERE accountId = ?
                """, arguments: [accountId]))
            let newer = labelJournal.written(accountId: accountId, since: listedSince)
            let hold = pending.union(newer)
            let have = Set(try String.fetchAll(db, sql: """
                SELECT messageId FROM message_label WHERE accountId = ? AND labelId = ?
                """, arguments: [accountId, labelId]))
            let staleAll = have.subtracting(listed).intersection(scope)
            let missingAll = listed.subtracting(have)
            let stale = staleAll.subtracting(hold)
            let missing = missingAll.subtracting(hold)
            var change = LabelMembershipChange(skipped: (staleAll.count - stale.count))

            for chunk in Self.chunks(Array(stale)) {
                try db.execute(sql: """
                    DELETE FROM message_label WHERE accountId = ? AND labelId = ?
                      AND messageId IN (\(databaseQuestionMarks(count: chunk.count)))
                    """, arguments: StatementArguments([accountId, labelId] + chunk))
                change.removed += db.changesCount
            }
            for chunk in Self.chunks(Array(missing)) {
                // Only messages this store holds: a listed id not stored yet is the backfill's to fetch.
                try db.execute(sql: """
                    INSERT INTO message_label (messageId, labelId, accountId)
                    SELECT id, ?, accountId FROM message
                    WHERE accountId = ? AND id IN (\(databaseQuestionMarks(count: chunk.count)))
                    ON CONFLICT(accountId, messageId, labelId) DO NOTHING
                    """, arguments: StatementArguments([labelId, accountId] + chunk))
                change.added += db.changesCount
            }
            // Held messages Gmail lists under the label and the store has without it count as skipped
            // too, but only those the store holds; counting unstored ids would only add noise.
            for chunk in Self.chunks(Array(missingAll.intersection(hold))) {
                change.skipped += try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM message WHERE accountId = ?
                      AND id IN (\(databaseQuestionMarks(count: chunk.count)))
                    """, arguments: StatementArguments([accountId] + chunk)) ?? 0
            }
            return change
        }
    }

    private static func chunks(_ ids: [String], size: Int = 500) -> [[String]] {
        stride(from: 0, to: ids.count, by: size).map { Array(ids[$0..<min($0 + size, ids.count)]) }
    }
}

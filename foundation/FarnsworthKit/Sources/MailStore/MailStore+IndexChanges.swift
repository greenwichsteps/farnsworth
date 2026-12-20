import Foundation
import GRDB

/// One message whose Spotlight entry may have to change (GRE-578), with the order it was recorded in.
///
/// `seq` is what makes acknowledging safe: a message recorded AGAIN after a batch was read gets a new
/// `seq`, so acknowledging the batch leaves the newer record behind instead of losing it.
public struct IndexChange: Equatable, Sendable {
    public let seq: Int64
    public let ref: MessageRef
    public init(seq: Int64, ref: MessageRef) { self.seq = seq; self.ref = ref }
}

/// Where the Spotlight backfill has got to: the oldest (date, id) already handed out (GRE-578).
public struct IndexCursor: Codable, Equatable, Sendable {
    public let date: Date
    public let id: String
    public init(date: Date, id: String) { self.date = date; self.id = id }
}

/// The Spotlight change log (GRE-578), kept by the WRITER, as `StoreChangeGeneration` is: no write path
/// can forget it, because SQLite itself records every change through triggers.
///
/// **TEMP triggers and a TEMP table, so this is not a migration.** They exist only on the connection
/// that created them and are never written to the database file: the store's schema is untouched, and
/// a build without this code opens the same file exactly as before. A `DatabasePool` has one writer
/// connection for its whole life and every write goes through it, which is the only connection that
/// needs them; reads never touch the table except through `dbWriter.write`.
///
/// What is recorded: a message inserted, deleted (cascades included: removing an account or resetting
/// its local copy records each of its messages) or with a changed subject, sender, snippet or date;
/// and a Spam, Trash or Draft label added or removed, which is what moves a message in or out of
/// Spotlight. Nothing else: marking read or starring changes nothing Spotlight holds.
///
/// Not persisted: changes recorded but not yet acknowledged when the app quits are lost. The indexer
/// drains within seconds of each write, and the design records the residue (GRE-578 ruling R2).
extension MailStore {
    /// The labels whose arrival or departure changes whether a message belongs in Spotlight.
    public static let indexTrackedLabels: [String] = ["SPAM", "TRASH", "DRAFT"]

    static let indexChangeTable = "spotlight_change"

    private static var trackedLabelList: String {
        indexTrackedLabels.map { "'\($0)'" }.joined(separator: ", ")
    }

    private static let indexTriggerNames = [
        "spotlight_message_insert", "spotlight_message_delete", "spotlight_message_update",
        "spotlight_label_insert", "spotlight_label_delete",
    ]

    /// The DDL `startTrackingIndexChanges` runs: the table and the five triggers.
    ///
    /// **Each body is an UPSERT, never `INSERT OR REPLACE`.** SQLite lets an outer statement's conflict
    /// clause override the one a trigger body names: under an outer `INSERT OR IGNORE`, a body's
    /// `OR REPLACE` becomes `OR IGNORE`, the re-recorded message keeps its OLD seq, and acknowledging
    /// the batch that held that seq loses the change (review M2, `IndexChangesTests`). An upsert's
    /// `ON CONFLICT ... DO UPDATE` is not a conflict clause in that sense and is not overridden.
    ///
    /// The new seq is `max(seq) + 1`, not AUTOINCREMENT, because an upsert's UPDATE has to name it.
    /// Safe against acknowledgement: between a peek and its acknowledgement rows are only added or
    /// moved up, so a re-recorded seq is always above every peeked one.
    ///
    /// **The bodies name the table without `temp.`**: before macOS 27, SQLite refuses a qualified name in a
    /// trigger's INSERT. A plain name is looked up in `temp` first, and `main` has no table called this.
    static let indexTrackingSQL: String = {
        let table = indexChangeTable
        func record(_ row: String, _ idColumn: String) -> String {
            """
            INSERT INTO \(table) (seq, accountId, messageId)
            VALUES ((SELECT IFNULL(MAX(seq), 0) + 1 FROM \(table)), \(row).accountId, \(row).\(idColumn))
            ON CONFLICT (accountId, messageId) DO UPDATE SET seq = excluded.seq;
            """
        }
        return """
            CREATE TEMP TABLE IF NOT EXISTS \(indexChangeTable) (
                seq INTEGER PRIMARY KEY,
                accountId TEXT NOT NULL,
                messageId TEXT NOT NULL,
                UNIQUE (accountId, messageId)
            );
            CREATE TEMP TRIGGER IF NOT EXISTS spotlight_message_insert AFTER INSERT ON main.message
            BEGIN \(record("new", "id")) END;
            CREATE TEMP TRIGGER IF NOT EXISTS spotlight_message_delete AFTER DELETE ON main.message
            BEGIN \(record("old", "id")) END;
            CREATE TEMP TRIGGER IF NOT EXISTS spotlight_message_update
            AFTER UPDATE OF subject, sender, snippet, internalDate ON main.message
            WHEN old.subject IS NOT new.subject OR old.sender IS NOT new.sender
              OR old.snippet IS NOT new.snippet OR old.internalDate IS NOT new.internalDate
            BEGIN \(record("new", "id")) END;
            CREATE TEMP TRIGGER IF NOT EXISTS spotlight_label_insert AFTER INSERT ON main.message_label
            WHEN new.labelId IN (\(trackedLabelList))
            BEGIN \(record("new", "messageId")) END;
            CREATE TEMP TRIGGER IF NOT EXISTS spotlight_label_delete AFTER DELETE ON main.message_label
            WHEN old.labelId IN (\(trackedLabelList))
            BEGIN \(record("old", "messageId")) END;
            """
    }()

    /// Begin recording. Idempotent: every statement is `IF NOT EXISTS`.
    public func startTrackingIndexChanges() async throws {
        try await dbWriter.writeWithoutTransaction { db in
            try db.inTransaction {
                try db.execute(sql: Self.indexTrackingSQL)
                return .commit
            }
        }
    }

    /// Stop recording and forget whatever was recorded (the Spotlight switch went off). Idempotent.
    public func stopTrackingIndexChanges() async throws {
        try await dbWriter.writeWithoutTransaction { db in
            try db.inTransaction {
                for name in Self.indexTriggerNames {
                    try db.execute(sql: "DROP TRIGGER IF EXISTS temp.\(name)")
                }
                try db.execute(sql: "DROP TABLE IF EXISTS temp.\(Self.indexChangeTable)")
                return .commit
            }
        }
    }

    /// The oldest `limit` recorded changes, without removing them. Empty when not tracking.
    public func pendingIndexChanges(limit: Int) async throws -> [IndexChange] {
        try await dbWriter.write { db in
            guard try Self.isTrackingIndexChanges(db) else { return [] }
            return try Row.fetchAll(db, sql: """
                SELECT seq, accountId, messageId FROM temp.\(Self.indexChangeTable) ORDER BY seq LIMIT ?
                """, arguments: [max(0, limit)]).map {
                IndexChange(seq: $0["seq"], ref: MessageRef(accountId: $0["accountId"], id: $0["messageId"]))
            }
        }
    }

    /// Remove exactly these records, by `seq`. A message recorded again since they were read keeps its
    /// newer record.
    public func acknowledgeIndexChanges(_ changes: [IndexChange]) async throws {
        guard !changes.isEmpty else { return }
        try await dbWriter.write { db in
            guard try Self.isTrackingIndexChanges(db) else { return }
            let seqs = try String(data: JSONEncoder().encode(changes.map(\.seq)), encoding: .utf8) ?? "[]"
            try db.execute(sql: """
                DELETE FROM temp.\(Self.indexChangeTable) WHERE seq IN (SELECT value FROM json_each(?))
                """, arguments: [seqs])
        }
    }

    private static func isTrackingIndexChanges(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM sqlite_temp_master WHERE type = 'table' AND name = ?)
            """, arguments: [indexChangeTable]) ?? false
    }

    /// Every account's messages, newest first, `limit` at a time from `cursor` (exclusive), each with
    /// its own labels: the Spotlight backfill's read (GRE-578). Keyset paged on
    /// `message_on_internalDate (internalDate, id)`, so a page from deep in the store costs the page,
    /// not the walk to it. A message with no date is never returned (GRE-578 ruling R3); the change log
    /// still indexes it if it changes.
    /// Every stored message Spotlight must not hold: labelled Spam, Trash or Draft (GRE-594). The
    /// launch reconcile deletes these from Spotlight, for changes the last run quit before draining
    /// (the change log is a TEMP table). Served by the `labelId` index.
    public func excludedFromIndexing() async throws -> [MessageRef] {
        try await dbWriter.read { db in
            try Row.fetchAll(db, sql: """
                SELECT DISTINCT messageId, accountId FROM message_label
                WHERE labelId IN (\(Self.trackedLabelList))
                """).map { MessageRef(accountId: $0["accountId"], id: $0["messageId"]) }
        }
    }

    public func messageSummariesForIndexing(olderThan cursor: IndexCursor?, limit: Int) async throws -> [MessageSummary] {
        let page = Self.indexingPageSQL(olderThan: cursor, limit: limit)
        return try await dbWriter.read { db in
            try Self.summaries(of: Message.fetchAll(db, sql: page.sql, arguments: page.arguments), in: db)
        }
    }

    /// The statement `messageSummariesForIndexing` runs, exposed for a plan test.
    static func indexingPageSQL(olderThan cursor: IndexCursor?, limit: Int) -> (sql: String, arguments: StatementArguments) {
        var filter = "m.internalDate IS NOT NULL"
        var arguments: StatementArguments = []
        if let cursor {
            // A row value, not `date < ? OR (date = ? AND id < ?)`: the OR form plans as a multi-index
            // OR and then sorts everything older than the cursor in a temp B-tree (`IndexPlanTests`).
            filter += " AND (m.internalDate, m.id) < (?, ?)"
            arguments += [cursor.date, cursor.id]
        }
        return (messageRowsSQL(where: filter) + "\nLIMIT \(max(0, limit))", arguments)
    }
}

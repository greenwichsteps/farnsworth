import Foundation
import GRDB
import Synchronization

public final class MailStore: Sendable {
    let dbWriter: any DatabaseWriter
    /// See `changeGeneration`. Held here because GRDB holds an observer weakly.
    let changes = StoreChangeGeneration()
    /// Which messages a sync ingest wrote labels for, kept only while a label reconciliation runs for
    /// the account (`MailStore+LabelReconciliation.swift`).
    let labelJournal = LabelJournal()
    /// Which messages had a queued change leave the queue, until a delta fetches them again
    /// (`MailStore+FlushJournal.swift`).
    let flushJournal = FlushJournal()
    /// Whether `resetSendingOutboxRowsOnce` has run on this store.
    let sendingRowsReset = Mutex<Bool>(false)
    /// Outbox rows already 'sending' when this store opened: a crash may have left them on their way
    /// to Gmail, so Cancel and Undo refuse them until `resetSendingOutboxRows` (fix round L9).
    let strandedSending = Mutex<Set<String>>([])
    /// Signs every queued send and change this store writes, and checks them on the way out
    /// (`QueueSigner`, `MailStore+SignedQueue.swift`).
    let queueSigner: QueueSigner

    /// In-memory store (tests). A key and ledger for this process: nothing outlives it.
    public convenience init() throws {
        try self.init(DatabaseQueue())
    }

    /// On-disk WAL store (production). `queue` has no default: a key made up here would refuse
    /// every row queued on an earlier launch. The app reads it from the keychain.
    public static func onDisk(at url: URL, queue: QueueProtection) throws -> MailStore {
        let pool = try DatabasePool(path: url.path)
        return try MailStore(pool, queue: queue)
    }

    /// `queue` defaults to a key and ledger for this process, for tests on a store that does not
    /// outlive them; a test that reopens a store and reads its queue passes the same value both times.
    ///
    /// The key is settled here, with the store open (`QueueProtection.resolvingKey`): a keychain with
    /// no key gets one only when no queued row carries a MAC.
    public init(_ dbWriter: any DatabaseWriter, queue: QueueProtection = .ephemeral()) throws {
        self.dbWriter = dbWriter
        try Self.migrator.migrate(dbWriter)
        let (stranded, signed) = try dbWriter.read { db in
            (try String.fetchAll(db, sql: "SELECT id FROM send_outbox WHERE status = 'sending'"),
             Self.signedRowsExist(db))
        }
        self.queueSigner = QueueSigner(queue.resolvingKey(signedRowsExist: signed))
        strandedSending.withLock { $0 = Set(stranded) }
        Self.pruneQueueLedger(in: dbWriter, signer: queueSigner)
        // After the migrator, so opening a store does not itself count as a change.
        dbWriter.add(transactionObserver: changes, extent: .observerLifetime)
    }

    // MARK: Labels
    public func upsertLabels(_ labels: [Label]) async throws {
        try await dbWriter.write { db in
            for label in labels { try label.upsert(db) }
        }
    }

    /// Just the ids, for the GRE-437 check that runs on every ingest. Cheaper than `allLabels()`, which
    /// fetches and sorts whole rows.
    /// Scoped to an account (GRE-205). No default: this is a sync-path method whose caller always
    /// knows its account, and the default was vestigial (see `allLabels` below for why one mattered).
    public func labelIDs(accountId: String) async throws -> Set<String> {
        try await dbWriter.read { db in
            Set(try String.fetchAll(db, sql: "SELECT id FROM label WHERE accountId = ?", arguments: [accountId]))
        }
    }

    /// Every label belonging to the accounts in scope (GRE-205).
    ///
    /// **It takes no default, and that is the whole point.** This method used to read
    /// `accountId: String = Account.migratedID`, and five UI call sites called it bare, so the sidebar
    /// listed the first account's folders while `unreadThreadCounts` counted every account's mail. A
    /// default is what hid that, and a default is what would hide the next one: a test whose fixture
    /// matches it cannot see the parameter at all.
    ///
    /// An empty `accounts` returns no labels rather than every label: the failure mode this whole
    /// slice exists to prevent is a query that quietly widens to everything when handed nothing.
    ///
    /// **The result is UNORDERED.** The old `.order(Column("name"))` was dropped: every consumer
    /// already imposes its own order (`SidebarModel`, `LabelSettingsModel` and `ReadingPaneModel.chips`
    /// each re-sort with `localizedCaseInsensitiveCompare`; `MailListModel.userLabels` and
    /// `FilterSettingsModel` build dictionaries), so the SQL order was incidental byte-order that
    /// nothing depended on. With two accounts unified there is no meaningful single order to promise
    /// anyway. Sort at the call site if you need one.
    public func allLabels(accounts: Set<String>) async throws -> [Label] {
        try await dbWriter.read { db in
            try Label.filter(accounts.contains(Column("accountId"))).fetchAll(db)
        }
    }

    /// `accountId` has no default (GRE-205): every caller already knows which account it is deleting
    /// from, and a default is exactly what let five UI call sites call `allLabels` bare above.
    public func deleteLabel(id: String, accountId: String) async throws {
        try await dbWriter.write { db in
            // By the pair, because the key is the pair now (GRE-205). `deleteOne(db, key:)` traps at
            // runtime on a composite key rather than failing to compile, which is how this surfaced:
            // a crashed test bundle, not a failed assertion.
            try db.execute(sql: "DELETE FROM label WHERE accountId = ? AND id = ?",
                           arguments: [accountId, id])
        }
    }

    // MARK: Threads
    public func upsertThreads(_ threads: [Thread]) async throws {
        try await dbWriter.write { db in for t in threads { try t.upsert(db) } }
    }

    /// Security review L2: fills whether Gmail confirmed the sender's domain if it was never captured
    /// (mail synced before it was kept, opened now). Never overwrites a stored verdict; this account only.
    public func captureSenderAuthenticated(messageID: String, accountId: String, confirmed: Bool) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: """
                UPDATE message SET senderAuthenticated = ?
                WHERE accountId = ? AND id = ? AND senderAuthenticated IS NULL
                """, arguments: [confirmed, accountId, messageID])
        }
    }

    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). A second account's
    /// colliding thread id cannot be returned in place of this one's.
    public func thread(id: String, accountId: String) async throws -> Thread? {
        try await dbWriter.read { db in
            try Thread.filter(Column("id") == id && Column("accountId") == accountId).fetchOne(db)
        }
    }

    // MARK: Messages
    /// A message saved WITHOUT reply headers keeps the ones stored (app/reply-headers-design.md), and
    /// likewise its List-Unsubscribe pair (GRE-574): the upsert writes every column, so a writer that
    /// does not know them would otherwise blank them. Each pair is kept on its own NULL, so a save that
    /// carries one pair and not the other keeps exactly the other.
    public func upsertMessages(_ messages: [Message]) async throws {
        try await upsertMessages(messages, labels: [])
    }

    /// The messages and their labels in ONE transaction (GRE-578 review M5). `Composer.placeLocally`
    /// wrote a new draft message and its DRAFT label in two, and a reader between them saw a message
    /// with no DRAFT label: the Spotlight indexer indexed the draft until the label's own change was
    /// drained. Each label is written as `upsertMessageLabels` writes it, after its message.
    public func upsertMessages(_ messages: [Message], labels: [MessageLabel]) async throws {
        try await dbWriter.write { db in
            for var m in messages {
                if m.messageIdHeader == nil || m.listUnsubscribeHeader == nil || m.senderAuthenticated == nil,
                   let kept = try Row.fetchOne(db, sql: """
                    SELECT messageIdHeader, referencesHeader, replyToHeader,
                           listUnsubscribeHeader, listUnsubscribePostHeader, senderAuthenticated FROM message
                    WHERE accountId = ? AND id = ?
                    """, arguments: [m.accountId, m.id]) {
                    if m.messageIdHeader == nil, let id: String = kept["messageIdHeader"] {
                        m.messageIdHeader = id
                        m.referencesHeader = kept["referencesHeader"]
                        m.replyToHeader = kept["replyToHeader"]
                    }
                    if m.listUnsubscribeHeader == nil, let list: String = kept["listUnsubscribeHeader"] {
                        m.listUnsubscribeHeader = list
                        m.listUnsubscribePostHeader = kept["listUnsubscribePostHeader"]
                    }
                    if m.senderAuthenticated == nil { m.senderAuthenticated = kept["senderAuthenticated"] }
                }
                try m.upsert(db)
            }
            for a in labels { try Self.link(a.labelId, to: a.messageId, accountId: a.accountId, in: db) }
        }
    }

    /// Fills a message's reply headers if it has none yet (an opened message's full download carries
    /// them). Never overwrites headers already captured, and touches only this account's row.
    public func captureReplyHeaders(messageID: String, accountId: String, messageId: String,
                                    references: String, replyTo: String) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: """
                UPDATE message SET messageIdHeader = ?, referencesHeader = ?, replyToHeader = ?
                WHERE accountId = ? AND id = ? AND messageIdHeader IS NULL
                """, arguments: [messageId, references, replyTo, accountId, messageID])
        }
    }

    /// GRE-574: fills a message's List-Unsubscribe pair if it was never captured (mail synced before
    /// they were kept, opened now). Never overwrites a captured pair; touches only this account's row.
    public func captureListUnsubscribe(messageID: String, accountId: String, listUnsubscribe: String,
                                       post: String) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: """
                UPDATE message SET listUnsubscribeHeader = ?, listUnsubscribePostHeader = ?
                WHERE accountId = ? AND id = ? AND listUnsubscribeHeader IS NULL
                """, arguments: [listUnsubscribe, post, accountId, messageID])
        }
    }

    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form and the lowest-account guess it
    /// stood in for are both gone). An id can match either account's row, and this one is read to
    /// decide WHICH THREAD to complete, so picking the wrong row would send the engine off to
    /// reconcile a thread in a mailbox it is not syncing.
    public func message(id: String, accountId: String) async throws -> Message? {
        try await dbWriter.read { db in
            try Message.filter(Column("id") == id && Column("accountId") == accountId).fetchOne(db)
        }
    }

    /// Scoped to an account (GRE-205), defaulted so every existing caller is unchanged while there is
    /// one. Unqualified this would union across accounts, which is right for a mailbox VIEW and wrong
    /// for a SYNC: the engine compares what it reads here against one Gmail account's answer.
    public func allMessageIDs(accountId: String = Account.migratedID) async throws -> [String] {
        try await dbWriter.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM message WHERE accountId = ?", arguments: [accountId])
        }
    }

    /// Which of `ids` this account has stored. Chunked under SQLite's variable limit.
    public func storedMessageIDs(among ids: [String], accountId: String) async throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        return try await dbWriter.read { db in
            var found: Set<String> = []
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                found.formUnion(try String.fetchAll(
                    db, sql: "SELECT id FROM message WHERE accountId = ? AND id IN (\(marks))",
                    arguments: StatementArguments([accountId] + chunk)))
            }
            return found
        }
    }

    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). A thread id identifies one
    /// thread per ACCOUNT now, so an engine reconciling one account's thread must not see another's
    /// messages in it -- it would treat them as extra and act on them.
    public func messages(inThread threadID: String, accountId: String) async throws -> [Message] {
        try await dbWriter.read { db in
            try Message.filter(Column("threadId") == threadID && Column("accountId") == accountId)
                .order(Column("internalDate"), Column("id"))
                .fetchAll(db)
        }
    }

    // MARK: Message-label associations
    /// Scoped to each row's OWN account (GRE-205 Task 2): `MessageLabel` already carries one, so this
    /// no longer needs to guess it from the message. See `link(_:to:accountId:in:)` below.
    public func upsertMessageLabels(_ associations: [MessageLabel]) async throws {
        try await dbWriter.write { db in
            for a in associations { try Self.link(a.labelId, to: a.messageId, accountId: a.accountId, in: db) }
        }
    }

    /// Write one `message_label` row for the account the CALLER names (GRE-205 Task 2).
    ///
    /// Every scoped triage write above goes through this with an `accountId` parameter that has no
    /// default, so those call sites cannot forget it or supply the wrong one. `upsertMessageLabels`
    /// passes `a.accountId`; `MessageLabel.accountId` itself has NO default either (GRE-205 Task 8), so
    /// a caller building one MUST name the message's own account (`Composer.placeLocally` does, with
    /// `Account.migratedID`, since `Composer` is still single-account per GRE-512). A label association
    /// belongs to whichever account owns the mail, so a mismatch there is not filed under the wrong one;
    /// the SELECT below finds no matching row and the write is skipped instead (see
    /// `MessageLabel.accountId` and `AccountTests.testALabelAssociationTakesItsAccountFromTheRow`).
    ///
    /// One real difference from the `upsert` it replaced: a row for a message that does not exist (in
    /// THIS account) is SKIPPED rather than throwing a foreign-key violation, because the SELECT finds
    /// no matching row to use. That is a weaker guard than before. It is tolerable because a label for
    /// mail we do not have says nothing; callers write the message in the same transaction
    /// (`Composer.placeLocally` too since GRE-578, through `upsertMessages(_:labels:)`).
    static func link(_ labelID: String, to messageID: String, accountId: String, in db: Database) throws {
        try db.execute(sql: #"""
            INSERT INTO message_label (messageId, labelId, accountId)
            SELECT id, ?, accountId FROM message WHERE id = ? AND accountId = ?
            ON CONFLICT(accountId, messageId, labelId) DO NOTHING
            """#, arguments: [labelID, messageID, accountId])
    }

    /// The inverse of `link`, for the account the CALLER names (GRE-205 Task 2). A record-based
    /// `delete(db)` would key on `MessageLabel.accountId`, which is exactly the field a caller must
    /// now be passing deliberately rather than relying on its struct default.
    static func unlink(_ labelID: String, from messageID: String, accountId: String, in db: Database) throws {
        try db.execute(sql: """
            DELETE FROM message_label WHERE messageId = ? AND labelId = ? AND accountId = ?
            """, arguments: [messageID, labelID, accountId])
    }

    /// Queue a mutation for the flusher, for the account the CALLER names (GRE-205 Task 2).
    ///
    /// The rebuilt table's foreign key is the pair `(accountId, messageId)`, so a mismatched account
    /// references a message that does not exist under it, SQLite raises a constraint error, and the
    /// WHOLE optimistic write rolls back: the user's triage neither shows locally nor reaches Gmail.
    /// Matching the account to the message is therefore the caller's job now, enforced by the `WHERE
    /// id = ? AND accountId = ?` below rather than guessed from the message alone.
    ///
    /// It THROWS rather than skipping when the message is unknown (in this account), which is the
    /// opposite of `link`'s choice and deliberate: a label for mail we do not have says nothing, but a
    /// queued change we silently drop is the user's action disappearing.
    ///
    /// Signed, with an id already SAVED in the ledger (`QueueSigner.takeID`, fix round M4), before
    /// the INSERT: a flush reading between the two never refuses it, and a crash after the insert
    /// loses nothing. If no id can be saved this throws, and the caller's whole write rolls back.
    /// The row's `accountId` comes from the message, which the WHERE pins to `accountId`, so the MAC
    /// is over the values the row will hold. The caller saves the ledger's record of the row after its
    /// transaction (`queueWrite`).
    static func enqueue(messageID: String, accountId: String, add: [String], remove: [String],
                        operation: String = "modify", signer: QueueSigner, in db: Database) throws {
        let id = try signer.takeID(for: QueueLedgerRow(accountId: accountId, messageId: messageID))
        let addLabels = add.joined(separator: ","), removeLabels = remove.joined(separator: ",")
        let createdAt = QueueSigner.stored(Date())
        let mac = signer.mac(mutationID: id, accountId: accountId, messageId: messageID, operation: operation,
                             addLabels: addLabels, removeLabels: removeLabels, createdAt: createdAt)
        try db.execute(sql: #"""
            INSERT INTO pending_mutation (id, accountId, messageId, addLabels, removeLabels,
                                          attempts, createdAt, operation, lastAttemptAt, mac)
            SELECT ?, accountId, id, ?, ?, 0, ?, ?, NULL, ? FROM message WHERE id = ? AND accountId = ?
            """#, arguments: [id, addLabels, removeLabels, createdAt, operation, mac, messageID, accountId])
        guard db.changesCount == 1 else {
            signer.revoke([id])
            throw MutationQueueError.unknownMessage(messageID)
        }
    }

    public enum MutationQueueError: Error, LocalizedError, Equatable {
        /// A triage action was raised against a message this store does not hold.
        case unknownMessage(String)
        public var errorDescription: String? { "That message is no longer in Farnsworth's mailbox." }
    }

    /// Authoritative label write for a set of messages: deletes every existing `message_label` row for
    /// those messages, then inserts `associations` (which must contain only labels for those messages).
    /// One transaction. This is how sync removes a label that Gmail removed (upsert alone never deletes).
    ///
    /// **Takes the account, because the delete is the most destructive statement in the store.**
    /// Unqualified, it removes every account's labels for these ids — and this is the AUTHORITATIVE
    /// re-ingest, so on an id collision the other account's message would be stripped of every
    /// mailbox it is in and given nothing back (the `associations` belong to the account syncing).
    /// That is GRE-290's "confidently wrong data" shape, one account over.
    public func replaceMessageLabels(forMessageIDs ids: Set<String>, with associations: [MessageLabel],
                                     accountId: String = Account.migratedID) async throws {
        guard !ids.isEmpty else { return }
        try await dbWriter.write { db in
            try Self.replaceLabels(forMessageIDs: ids, with: associations, accountId: accountId, in: db)
        }
    }

    static func replaceLabels(forMessageIDs ids: Set<String>, with associations: [MessageLabel],
                              accountId: String, in db: Database) throws {
        guard !ids.isEmpty else { return }
        try db.execute(sql: """
            DELETE FROM message_label WHERE accountId = ?
              AND messageId IN (\(databaseQuestionMarks(count: ids.count)))
            """, arguments: StatementArguments([accountId] + Array(ids)))
        // `accountId` here, not `a.accountId`: this is the authoritative write for ONE account (the
        // account syncing), already named by the caller, so there is no guess left to make (GRE-205
        // Task 2). `a.accountId` would be redundant when the caller upholds its own contract and wrong
        // to trust otherwise, since this is the write GRE-290 calls "confidently wrong data" when it
        // lands on the other account's colliding row.
        for a in associations { try link(a.labelId, to: a.messageId, accountId: accountId, in: db) }
    }

    /// The whole of a sync ingest's store write, in ONE transaction (progressive sync final review,
    /// FR-I1): upsert the threads and messages, read which messages have an un-flushed
    /// `pending_mutation` and which labels this account knows, then replace every other message's
    /// label set with the server's.
    ///
    /// **Why one transaction.** This used to be three: threads, messages, then labels. Anything that
    /// stopped the task between them (a window close cancelling the backfill, sign-out, quit, a
    /// `reconcileLabels` delete landing in the gap, GRE-437) left committed messages with NO labels:
    /// absent from the Inbox and every label, and never retried, because the backfill treats a stored
    /// id as done. Under the old whole-mailbox sync an interrupted run re-ingested from message 1;
    /// the backfill is the first writer for which stored means finished, so the rows and their
    /// labels must land together or not at all.
    ///
    /// The semantics are exactly the old three-step ingest's:
    /// - messages with a pending mutation keep their local labels (the `MutationFlusher` owns them),
    ///   so a sync never undoes an un-flushed triage;
    /// - an association naming a label this account does not hold is dropped rather than failing the
    ///   write (GRE-437's hard guarantee; adopting the label is the caller's job, before this, since it
    ///   needs the network);
    /// - the label write is authoritative, scoped to `accountId`, through `replaceLabels`.
    ///
    /// The caller stamps `accountId` onto the threads and messages, as before.
    ///
    /// `heldIfFlushedSince`: a delta passes when it began, and the labels of any message whose queued
    /// change left the queue since then are left alone too, as the fetched labels may predate that
    /// change (review 1-sync-store #5). Read inside the write, beside the pending guard.
    public func ingestSynced(threads: [Thread], messages: [Message], labels: [MessageLabel],
                             accountId: String, heldIfFlushedSince: Date? = nil) async throws {
        try await dbWriter.write { db in
            for t in threads { try t.upsert(db) }
            for m in messages { try m.upsert(db) }
            let pending = Set(try String.fetchAll(db, sql: """
                SELECT DISTINCT messageId FROM pending_mutation WHERE accountId = ?
                """, arguments: [accountId]))
            let flushed = heldIfFlushedSince.map { flushJournal.noted(accountId: accountId, since: $0) } ?? []
            let ids = Set(messages.map(\.id)).subtracting(pending).subtracting(flushed)
            let known = Set(try String.fetchAll(db, sql: "SELECT id FROM label WHERE accountId = ?",
                                                arguments: [accountId]))
            let safe = labels.filter { ids.contains($0.messageId) && known.contains($0.labelId) }
            try Self.replaceLabels(forMessageIDs: ids, with: safe, accountId: accountId, in: db)
            // Inside the write, so a reconciliation's own write (also on the single writer) sees it or
            // runs entirely before it.
            labelJournal.record(ids, accountId: accountId)
        }
    }
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). The label match also
    /// carries `accountId`, so a second account's colliding message id cannot be returned for this
    /// account's label.
    public func messages(withLabel labelID: String, accountId: String) async throws -> [Message] {
        try await dbWriter.read { db in
            try Message.fetchAll(db, sql: """
                SELECT message.* FROM message
                JOIN message_label ON message_label.messageId = message.id
                                  AND message_label.accountId = message.accountId
                WHERE message_label.labelId = ? AND message.accountId = ?
                ORDER BY message.id
                """, arguments: [labelID, accountId])
        }
    }
    /// Takes an account, unlike the reads above, because this one DESTROYS rows: unqualified, it
    /// would delete every account's message carrying one of these ids, and a collision would take the
    /// wrong mailbox's mail with it. **No default** (GRE-205 Task 8): every caller must name the
    /// account it is deleting from.
    ///
    /// Their queued changes go with them (the cascade), and leave the queue's ledger after the
    /// commit, found by what the ledger recorded for each (`QueueLedgerRow`), not by the database.
    public func deleteMessages(ids: [String], accountId: String) async throws {
        guard !ids.isEmpty else { return }
        try await dbWriter.write { db in
            try db.execute(sql: """
                DELETE FROM message WHERE accountId = ? AND id IN (\(databaseQuestionMarks(count: ids.count)))
                """, arguments: StatementArguments([accountId] + ids))
        }
        queueSigner.revoke(accountId: accountId, messageIds: Set(ids))
        queueSigner.persistSoon()
    }

    // MARK: Bodies
    public func setBody(_ body: MessageBody, messageID: String) async throws {
        var record = body
        record.messageId = messageID
        let toSave = record
        try await dbWriter.write { db in try toSave.upsert(db) }
    }
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). A second account's
    /// colliding message id cannot return that account's cached body in place of this one's.
    public func body(messageID: String, accountId: String) async throws -> MessageBody? {
        try await dbWriter.read { db in
            try MessageBody.filter(Column("messageId") == messageID && Column("accountId") == accountId).fetchOne(db)
        }
    }

    /// Its own constant so `IndexPlanTests` plans the statement that RUNS.
    static let inviteSequencesSQL = """
        SELECT b.messageId, b.calendarSequence, m.internalDate FROM message_body b
        LEFT JOIN message m ON m.accountId = b.accountId AND m.id = b.messageId
        WHERE b.accountId = ? AND b.calendarUID = ?
        """

    /// The stored invitations of one account sharing a calendar `UID` (GRE-382), for "Updated": a message
    /// is an update when another with the same UID holds a lower SEQUENCE. Filter-based, account-scoped.
    public func inviteSequences(accountId: String, uid: String) async throws
        -> [(messageId: String, sequence: Int, internalDate: Date?)] {
        try await dbWriter.read { db in
            try Row.fetchAll(db, sql: Self.inviteSequencesSQL, arguments: [accountId, uid])
                .map { (messageId: $0["messageId"], sequence: $0["calendarSequence"] ?? 0, internalDate: $0["internalDate"]) }
        }
    }

    // MARK: Attachments
    public func upsertAttachment(_ attachment: Attachment) async throws {
        try await dbWriter.write { db in try attachment.upsert(db) }
    }
    /// A message's attachment rows, replaced as one write (review of the 2026-11-03 merge): a reopened
    /// draft loads exactly these and writes them back, so a set left half recorded by an interruption
    /// would be written back without the rest, and rows from an earlier download under ids Gmail has
    /// since changed would be written back twice.
    public func replaceAttachments(forMessage messageID: String, accountId: String,
                                   with attachments: [Attachment]) async throws {
        try await dbWriter.write { db in
            try Attachment.filter(Column("messageId") == messageID && Column("accountId") == accountId).deleteAll(db)
            for attachment in attachments { try attachment.upsert(db) }
        }
    }
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). See
    /// `body(messageID:accountId:)`.
    public func attachments(forMessage messageID: String, accountId: String) async throws -> [Attachment] {
        try await dbWriter.read { db in
            try Attachment.filter(Column("messageId") == messageID && Column("accountId") == accountId).fetchAll(db)
        }
    }

    // MARK: Drafts
    public func upsertDraft(_ draft: Draft) async throws {
        try await dbWriter.write { db in try draft.upsert(db) }
    }
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). See
    /// `thread(id:accountId:)`.
    public func draft(id: String, accountId: String) async throws -> Draft? {
        try await dbWriter.read { db in
            try Draft.filter(Column("id") == id && Column("accountId") == accountId).fetchOne(db)
        }
    }
    /// The draft whose message this is (a compose window per draft: the message changes on every save,
    /// the draft id does not). Drafts are few, so no index.
    public func draft(forMessage messageId: String, accountId: String) async throws -> Draft? {
        try await dbWriter.read { db in
            try Draft.filter(Column("messageId") == messageId && Column("accountId") == accountId).fetchOne(db)
        }
    }
    /// A Gmail draft id, and the account that owns it. Destructive, so it names the account for the
    /// same reason `deleteMessages` does. **No default** (GRE-205 Task 8).
    public func deleteDraft(id: String, accountId: String) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: "DELETE FROM draft WHERE accountId = ? AND id = ?",
                           arguments: [accountId, id])
        }
    }

    // MARK: Sync state (singleton row id = 1)
    /// Keyed by account (GRE-205), defaulted so every existing caller is unchanged while there is
    /// one. `fetchOne(db, key:)` is safe here because the key is a single column again — it is the
    /// account rather than the old hardcoded `1`.
    public func syncState(accountId: String = Account.migratedID) async throws -> SyncState? {
        try await dbWriter.read { db in try SyncState.fetchOne(db, key: accountId) }
    }
    public func setSyncState(_ state: SyncState) async throws {
        try await dbWriter.write { db in try state.upsert(db) }
    }

    /// The cursor, and when it moved. `setSyncState` upserts the whole row, which would reset
    /// `backfillCompletedAt` on every delta (progressive sync, 2026-09-25). Every engine write of the
    /// cursor goes through here, and the engine writes only when the cursor moved, so `lastDeltaAt` is
    /// when it last moved (2026-12-10: how old a cursor Gmail refused was, for the `historyTooOld` log).
    public func setHistoryId(_ historyId: String, accountId: String, at date: Date = Date()) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: """
                INSERT INTO sync_state (accountId, historyId, lastDeltaAt) VALUES (?, ?, ?)
                ON CONFLICT(accountId) DO UPDATE SET historyId = excluded.historyId, lastDeltaAt = excluded.lastDeltaAt
                """, arguments: [accountId, historyId, date])
        }
    }

    /// Sets the stamp directly, with no reopen bookkeeping. The engine does not call this: it reopens
    /// through `reopenBackfill` and stamps through `stampBackfillCompleted`, which together stop a
    /// pass stamping over a reopen that landed while it ran (FR-I2). Nil puts the account back in
    /// `accountsNeedingBackfill`.
    public func setBackfillCompleted(accountId: String, at date: Date?) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE sync_state SET backfillCompletedAt = ? WHERE accountId = ?",
                           arguments: [date, accountId])
        }
    }

    /// Hand the account back to the backfill: clear the stamp and record WHEN, in one statement.
    ///
    /// The time is what makes a reopen stick (progressive sync final review, FR-I2). A pass lists the
    /// mailbox at its start and can run for over an hour; a delta that meanwhile cannot fetch a NEW
    /// message only nils a stamp that is already nil, and the pass then finishes against its OLD
    /// listing, stamps complete, and the new message is never fetched. `stampBackfillCompleted`
    /// refuses to stamp when a reopen is at or after the pass's start, so that pass reports
    /// `.incomplete` and the next one lists again.
    public func reopenBackfill(accountId: String, at date: Date = Date()) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: """
                UPDATE sync_state SET backfillCompletedAt = NULL, backfillReopenedAt = ?
                WHERE accountId = ?
                """, arguments: [Self.preciseTimestamp(date), accountId])
        }
    }

    /// Reopen the backfill AND ask its next pass to bring every stored message's labels back in line
    /// with Gmail (FR-I3). Only the `historyTooOld` fallback calls this.
    ///
    /// The delta keeps stored mail's labels current, and `historyTooOld` means it could not: Gmail no
    /// longer has the history since our cursor. Phase 1 then refreshes the newest 250 and an ordinary
    /// pass skips every stored id, so older mail archived, read, trashed or relabelled while we were
    /// away would keep its stale labels for good. Since 2026-12-10 the next pass RECONCILES the labels
    /// (`SyncEngine.reconcileLabelMembership`: each label listed, membership set to match) instead of
    /// re-fetching every message, which took about 8 hours on a 136k-message mailbox.
    public func requestBackfillRefresh(accountId: String, at date: Date = Date()) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: """
                UPDATE sync_state
                SET backfillRefresh = 1, backfillCompletedAt = NULL, backfillReopenedAt = ?
                WHERE accountId = ?
                """, arguments: [Self.preciseTimestamp(date), accountId])
        }
    }

    /// End a refresh (FR-I3, amended; a label reconciliation since 2026-12-10): the pass whose
    /// reconciliation finished clears the flag, whatever its fetch of unstored mail does next, so an id
    /// Gmail lists but never serves cannot keep a refresh alive. Unserved ids stay unstored, so ordinary
    /// listed-minus-stored passes still pick them up.
    ///
    /// Guarded exactly like the completion stamp: a refresh requested at or after `passStartedAt`
    /// (itself a reopen) must survive, since this pass listed before it. Returns whether it cleared.
    @discardableResult
    public func finishRefreshSweep(accountId: String, passStartedAt: Date) async throws -> Bool {
        try await dbWriter.write { db in
            try db.execute(sql: """
                UPDATE sync_state SET backfillRefresh = 0
                WHERE accountId = ? AND (backfillReopenedAt IS NULL OR backfillReopenedAt < ?)
                """, arguments: [accountId, Self.preciseTimestamp(passStartedAt)])
            return db.changesCount == 1
        }
    }

    /// Stamp the backfill complete ONLY if nothing reopened it since `passStartedAt`, the moment the
    /// pass took before it listed. Returns whether it stamped; false means the pass finished against
    /// a listing that a reopen has since overtaken, and the caller must run another pass.
    ///
    /// Clears a requested refresh (FR-I3) in the SAME statement, so the flag survives exactly when
    /// the stamp is refused: a refresh requested mid-pass is also a reopen, and the next pass reads
    /// the flag again.
    public func stampBackfillCompleted(accountId: String, passStartedAt: Date,
                                       at date: Date = Date()) async throws -> Bool {
        try await dbWriter.write { db in
            try db.execute(sql: """
                UPDATE sync_state SET backfillCompletedAt = ?, backfillRefresh = 0
                WHERE accountId = ? AND (backfillReopenedAt IS NULL OR backfillReopenedAt < ?)
                """, arguments: [date, accountId, Self.preciseTimestamp(passStartedAt)])
            return db.changesCount == 1
        }
    }

    /// `backfillReopenedAt` and a pass's start are compared at MICROSECOND precision, as strings in
    /// GRDB's own layout with six fractional digits instead of three.
    ///
    /// GRDB binds a `Date` to the millisecond, and at that precision an ordinary sequence ties:
    /// Phase 1 reopens at its end and a backfill pass started right after it lands in the same
    /// millisecond, so `reopenedAt < passStart` is false and a perfectly good pass refuses to stamp.
    /// Six digits keep the strict comparison the safe direction (a genuine tie still runs one more
    /// pass) without that false tie. The layout is GRDB's, so the strings still sort against each
    /// other and still decode into `SyncState.backfillReopenedAt` (GRDB reads the first three
    /// fractional digits and ignores the rest).
    static func preciseTimestamp(_ date: Date) -> String {
        let t = date.timeIntervalSince1970
        let seconds = t.rounded(.down)
        let micros = min(Int(((t - seconds) * 1_000_000).rounded(.down)), 999_999)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: Date(timeIntervalSince1970: seconds)) + String(format: ".%06d", micros)
    }

    /// Accounts whose Phase 1 has run (they have a cursor) and whose backfill has not finished.
    public func accountsNeedingBackfill() async throws -> [String] {
        try await dbWriter.read { db in
            try String.fetchAll(db, sql: """
                SELECT a.id FROM account a
                JOIN sync_state s ON s.accountId = a.id
                WHERE s.historyId IS NOT NULL AND s.backfillCompletedAt IS NULL
                ORDER BY a.sortIndex, a.addedAt, a.id
                """)
        }
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("createLabel") { db in
            try db.create(table: "label") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("type", .text).notNull()
                t.column("textColor", .text)
                t.column("bgColor", .text)
                t.column("messageListVisibility", .text)
                t.column("labelListVisibility", .text)
            }
        }
        migrator.registerMigration("createThreadAndMessage") { db in
            try db.create(table: "thread") { t in
                t.primaryKey("id", .text)
                t.column("historyId", .text)
                t.column("snippet", .text)
                t.column("lastMessageDate", .datetime)
            }
            try db.create(table: "message") { t in
                t.primaryKey("id", .text)
                t.column("threadId", .text).notNull().references("thread", onDelete: .cascade)
                t.column("sender", .text)
                t.column("toRecipients", .text)
                t.column("cc", .text)
                t.column("bcc", .text)
                t.column("subject", .text)
                t.column("snippet", .text)
                t.column("internalDate", .datetime)
                t.column("sizeEstimate", .integer)
                t.column("hasAttachments", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("createMessageLabel") { db in
            try db.create(table: "message_label") { t in
                t.column("messageId", .text).notNull().references("message", onDelete: .cascade)
                t.column("labelId", .text).notNull().references("label", onDelete: .cascade)
                t.primaryKey(["messageId", "labelId"])
            }
            try db.create(index: "message_label_on_labelId", on: "message_label", columns: ["labelId"])
        }
        migrator.registerMigration("createMessageBody") { db in
            try db.create(table: "message_body") { t in
                t.primaryKey("messageId", .text).references("message", onDelete: .cascade)
                t.column("html", .text)
                t.column("plain", .text)
                t.column("cachedAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("createAttachmentDraftSyncState") { db in
            try db.create(table: "attachment") { t in
                t.primaryKey("id", .text)
                t.column("messageId", .text).notNull().references("message", onDelete: .cascade)
                t.column("filename", .text)
                t.column("mimeType", .text)
                t.column("size", .integer)
                t.column("filePath", .text)
                t.column("downloadedAt", .datetime)
            }
            try db.create(table: "draft") { t in
                t.primaryKey("id", .text)
                t.column("messageId", .text).references("message", onDelete: .setNull)
            }
            try db.create(table: "sync_state") { t in
                t.primaryKey("id", .integer)
                t.column("historyId", .text)
                t.column("lastFullSyncAt", .datetime)
                t.column("lastDeltaAt", .datetime)
            }
        }
        migrator.registerMigration("createMessageFTS") { db in
            try db.create(virtualTable: "message_ft", using: FTS5()) { t in
                t.synchronize(withTable: "message")
                t.column("subject")
                t.column("sender")
                t.column("snippet")
            }
        }
        migrator.registerMigration("createPendingMutation") { db in
            try db.create(table: "pending_mutation") { t in
                t.primaryKey("id", .text)
                t.column("messageId", .text).notNull().references("message", onDelete: .cascade)
                t.column("addLabels", .text).notNull()
                t.column("removeLabels", .text).notNull()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("createdAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("addDraftThreadId") { db in
            try db.alter(table: "draft") { t in t.add(column: "threadId", .text) }
        }
        migrator.registerMigration("addMutationOperation") { db in
            try db.alter(table: "pending_mutation") { t in
                t.add(column: "operation", .text).notNull().defaults(to: "modify")
            }
        }
        migrator.registerMigration("createSendOutbox") { db in
            try db.create(table: "send_outbox") { t in
                t.primaryKey("id", .text)
                t.column("draftId", .text)
                t.column("threadId", .text)
                t.column("toSummary", .text).notNull()
                t.column("subject", .text).notNull()
                t.column("status", .text).notNull()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("lastError", .text)
                t.column("createdAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("addOutboxLastAttemptAt") { db in
            try db.alter(table: "send_outbox") { t in t.add(column: "lastAttemptAt", .datetime) }
        }
        migrator.registerMigration("addForeignKeyIndexes") { db in
            // SQLite does not auto-index FK child columns. `message.threadId` is the hottest column in the
            // schema (every thread-summary list query `WHERE threadId IN (...)`, every messages(inThread:),
            // and unreadMessageIDs all filter/group by it); `attachment.messageId` is the per-message
            // attachment lookup. Both full-scanned their table until now (GRE-182). See IndexPlanTests.
            try db.create(index: "message_on_threadId", on: "message", columns: ["threadId"])
            try db.create(index: "attachment_on_messageId", on: "attachment", columns: ["messageId"])
        }
        migrator.registerMigration("addMutationLastAttemptAt") { db in
            try db.alter(table: "pending_mutation") { t in t.add(column: "lastAttemptAt", .datetime) }
        }
        migrator.registerMigration("addMessageDateIndex") { db in
            // GRE-448: unthreaded lists order every message by date. `(internalDate, id)` rather than the
            // date alone so the `id` tiebreak rides the index too; a date-only index still sorts each tie
            // group in a temp B-tree. See `MailStore.messageRowsSQL` and IndexPlanTests. Runs at launch on
            // existing stores.
            try db.create(index: "message_on_internalDate", on: "message", columns: ["internalDate", "id"])
        }
        migrator.registerMigration("addInlineImages") { db in
            // GRE-188 §5.2. One row per (message, Content-ID); the bytes are in a file, not in SQLite.
            // The primary key's leading column serves the per-message lookup, so no extra index.
            try db.create(table: "inline_image") { t in
                t.column("messageId", .text).notNull().references("message", onDelete: .cascade)
                t.column("contentId", .text).notNull()
                t.column("mimeType", .text).notNull()
                t.column("filePath", .text).notNull()
                t.primaryKey(["messageId", "contentId"])
            }
            // Set by every body fetch. NULL on a body cached before GRE-188, which is what lets the open
            // flow fetch that body once more and save its images (the catch-up rule).
            try db.alter(table: "message_body") { t in t.add(column: "inlineImagesCheckedAt", .datetime) }
        }
        migrator.registerMigration("createImageTrustedSender") { db in
            // GRE-188 §7.3: senders whose remote images always load. Device-local presentation state.
            try db.create(table: "image_trusted_sender") { t in
                t.primaryKey("address", .text)
                t.column("addedAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("addOutboxSendAfter") { db in
            // GRE-200 Undo Send: the earliest moment the flusher may send this row. NULL means now,
            // which is every row written before this column existed.
            try db.alter(table: "send_outbox") { t in t.add(column: "sendAfter", .datetime) }
        }
        migrator.registerMigration("createAccount") { db in
            // GRE-205 step one: give every row an owner, and change nothing else. Queries stay
            // account-blind, which is exactly right while there is one account, and is what makes this
            // migration provably behaviour-preserving.
            try db.create(table: "account") { t in
                t.primaryKey("id", .text)
                t.column("email", .text)
                t.column("displayName", .text)
                t.column("addedAt", .datetime).notNull()
                t.column("sortIndex", .integer).notNull().defaults(to: 0)
            }
            try db.execute(sql: "INSERT INTO account (id, email, displayName, addedAt, sortIndex) VALUES (?, NULL, NULL, ?, 0)",
                           arguments: [Account.migratedID, Date()])

            // NOT NULL with a default, and deliberately NO foreign key. SQLite's ALTER TABLE ADD
            // COLUMN accepts a REFERENCES clause only when the default is NULL, so a FK here would
            // mean rebuilding and copying six tables for a constraint nothing can violate yet: the
            // only writer of these columns is this migration, and the only account is the one it just
            // inserted. The FK arrives with the composite keys in step two, which rebuilds `thread`
            // and `label` anyway (their ids are per-account: every account has an `INBOX`).
            for table in ["message", "thread", "label", "sync_state", "pending_mutation", "send_outbox"] {
                try db.alter(table: table) { t in
                    t.add(column: "accountId", .text).notNull().defaults(to: Account.migratedID)
                }
            }
            // The three that will carry a WHERE on it. `sync_state`, `pending_mutation` and
            // `send_outbox` are small enough to scan.
            // `message_on_accountId` and `thread_on_accountId` are NOT recreated. They existed when
            // the key was `id` alone; now `message_on_account_threadId` and `thread`'s own
            // primary-key index both lead with `accountId`. Measured on 20,000 messages: dropping
            // them leaves `PerfBudgetTests` green, so they were pure write cost on every synced row.
            //
            // **And there is deliberately NO single-column index on `message_label(labelId)`, which
            // is the counter-intuitive one.** A review asked for it, reasoning that `labelId = ?` is
            // the filter behind every mailbox list and that `EXPLAIN QUERY PLAN` showed a full scan
            // of `message_label` without it. That plan was taken on an EMPTY schema. On 20,000
            // messages the index makes things WORSE: the planner prefers it to the composite
            // `(accountId, labelId)` and `threadSummaries(inLabel:)` goes from inside the budget to
            // **15.6s** against a 5s catastrophe budget, with `threadSummariesAllMail` at 7.0s.
            // Removing it, the suite passes. **A query plan on an empty table is a statement about
            // the planner's defaults, not about the query** — SQLite chooses differently once it has
            // rows to estimate from. Measure index changes against `PerfBudgetTests`; do not reason
            // about them from a plan alone.
            try db.create(index: "label_on_accountId", on: "label", columns: ["accountId"])
        }
        // GRE-205 step two: a label's identity is (account, id), not id.
        //
        // This is the collision that is CERTAIN rather than merely possible: every Gmail account has
        // an `INBOX`, a `STARRED`, a `TRASH`. With `id` alone as the key, adding a second account
        // overwrote the first account's rows, taking its label names, colours and visibility settings
        // with them.
        //
        // The 95 places that filter `message_label.labelId = 'INBOX'` need NO change, and that is the
        // point. With one account the behaviour is byte-identical; with several, an unqualified filter
        // unions them, which IS the unified view the founder asked for. Separating comes later, by
        // adding a predicate on `message.accountId`, which already exists.
        //
        // **The order below is load-bearing, and the obvious order does not work.** SQLite rewrites
        // other tables' REFERENCES clauses on a RENAME only while foreign keys are ENABLED, and they
        // are disabled here (`.deferred`) because a referenced table cannot otherwise be dropped. So
        // building `message_label_new` against `label_new` and renaming afterwards leaves it pointing
        // at `main.label_new`, which no longer exists: every later insert fails with "no such table".
        // Measured, not reasoned. Instead the OLD tables move aside first, so every new table names
        // its final target and nothing is renamed after a reference is made to it.
        migrator.registerMigration("labelsAreScopedToAnAccount", foreignKeyChecks: .deferred) { db in
            try db.rename(table: "label", to: "label_old")
            try db.rename(table: "message_label", to: "message_label_old")

            try db.create(table: "label") { t in
                t.column("id", .text).notNull()
                t.column("accountId", .text).notNull().references("account", onDelete: .cascade)
                t.column("name", .text).notNull()
                t.column("type", .text).notNull()
                t.column("textColor", .text)
                t.column("bgColor", .text)
                t.column("messageListVisibility", .text)
                t.column("labelListVisibility", .text)
                t.primaryKey(["accountId", "id"])
            }
            try db.execute(sql: #"""
                INSERT INTO label (id, accountId, name, type, textColor, bgColor,
                                   messageListVisibility, labelListVisibility)
                SELECT id, accountId, name, type, textColor, bgColor,
                       messageListVisibility, labelListVisibility FROM label_old
                """#)

            // `message_label` carries the account so the foreign key can be the composite one, which
            // is what keeps GRE-485's CASCADE alive: deleting a label still deletes its associations,
            // and now deletes only that ACCOUNT's.
            try db.create(table: "message_label") { t in
                t.column("messageId", .text).notNull().references("message", onDelete: .cascade)
                t.column("labelId", .text).notNull()
                t.column("accountId", .text).notNull()
                t.primaryKey(["messageId", "labelId"])
                t.foreignKey(["accountId", "labelId"], references: "label",
                             columns: ["accountId", "id"], onDelete: .cascade)
            }
            // The account comes from the MESSAGE, which is the only thing that knows it. A label
            // association belongs to whichever account owns the mail.
            try db.execute(sql: #"""
                INSERT INTO message_label (messageId, labelId, accountId)
                SELECT ml.messageId, ml.labelId, m.accountId
                FROM message_label_old ml JOIN message m ON m.id = ml.messageId
                """#)

            try db.drop(table: "message_label_old")
            try db.drop(table: "label_old")

            // SQLite does not auto-index a foreign key's child columns (the GRE-182 lesson), and this
            // pair is read on every label mailbox.
            try db.create(index: "message_label_on_labelId", on: "message_label",
                          columns: ["accountId", "labelId"])
        }
        // GRE-205: one mailbox, at most one account row. Appended last, as every migration must be.
        //
        // `AccountManager.adopt` already refuses a duplicate, but that check is a read followed by a
        // write across two awaits with nothing serialising them, so two adoptions racing between the
        // read and the insert both pass it. Two rows over one Gmail account doubles every message,
        // splits the sync cursor, and cannot be detected afterwards — the one failure here that loses
        // data — so it is worth making impossible rather than improbable.
        //
        // NULLs are DISTINCT to SQLite, so any number of accounts may still have an unresolved
        // address; that blind spot is handled in Swift. `COLLATE NOCASE` folds ASCII only, where
        // `sameMailbox` folds Unicode, so this index is a backstop rather than a restatement.
        migrator.registerMigration("oneAccountPerMailbox") { db in
            try db.execute(sql: "CREATE UNIQUE INDEX account_on_email ON account(email COLLATE NOCASE)")
        }
        // GRE-205 step four: a message's identity is (account, id), and so is a thread's.
        //
        // **Why this is not optional.** Measured 2026-09-23 (`evidence/2026-09-23-gmail-id-structure.md`):
        // a Gmail message id is `(epoch_ms << 20) | 20 bits`, so ids are time-derived rather than
        // random and two accounts' ids come from the same clock. Google documents the field at
        // `users/{userId}/messages/{id}` — a name WITHIN a user, never claimed unique outside one.
        // With `id` alone as the key, ingesting a second account's mail UPSERTS over the first
        // account's message: body, labels and thread all become the other account's, silently. That
        // is the label collision this migrator already fixed once, one level down.
        //
        // **Measured cost, so nobody has to wonder whether this freezes a launch:** 1.26 seconds for
        // 200,382 messages, including the full-text rebuild, and 0.05s on the founder's real store.
        // It runs once, inside `MailStore.onDisk`, before the window is drawn.
        //
        // **Order is load-bearing, and the obvious order does not work.** Every old table moves aside
        // FIRST, because SQLite rewrites other tables' `REFERENCES` clauses on a RENAME only while
        // foreign keys are ENABLED — and they are not, during a rebuild. Creating `message_new` and
        // renaming it last leaves every dependent table pointing at `main.message_new`.
        //
        // **The FTS index is rebuilt rather than migrated.** `message_ft` is an EXTERNAL-CONTENT FTS5
        // table (`content='message'`): it stores no text and resolves every hit through `message`'s
        // ROWID, maintained by three GRDB-generated triggers that live on the `message` table and die
        // with it. The virtual table is therefore DROPPED and recreated with `synchronize`, which
        // repopulates the index and, just as importantly, recreates the three triggers on the new
        // table so mail arriving afterwards is indexed at all.
        //
        // Rowids are also carried across explicitly, and it is worth being accurate about why: the
        // two were measured against each other, and they are NOT redundant. Removing the rowid copy
        // while keeping the rebuild passes every test; removing the rebuild while keeping the rowid
        // copy does not. **The rebuild is what makes this correct.** The copy is kept because it is
        // one column in a SELECT and it means the migration does not silently renumber every row of
        // the user's mail — but nothing here depends on it, and a future reader should not treat it
        // as a safety net it is not.
        migrator.registerMigration("messagesAreScopedToAnAccount", foreignKeyChecks: .deferred) { db in
            for table in ["thread", "message", "message_body", "attachment", "draft",
                          "pending_mutation", "inline_image", "message_label"] {
                try db.rename(table: table, to: table + "_old")
            }

            try db.create(table: "thread") { t in
                t.column("id", .text).notNull()
                t.column("accountId", .text).notNull().references("account", onDelete: .cascade)
                t.column("historyId", .text)
                t.column("snippet", .text)
                t.column("lastMessageDate", .datetime)
                t.primaryKey(["accountId", "id"])
            }
            try db.execute(sql: """
                INSERT INTO thread (rowid, id, accountId, historyId, snippet, lastMessageDate)
                SELECT rowid, id, accountId, historyId, snippet, lastMessageDate FROM thread_old
                """)

            // No separate foreign key to `account`: the composite one to `thread` already forces this
            // row's account to equal its thread's, and deleting an account cascades through it.
            try db.create(table: "message") { t in
                t.column("id", .text).notNull()
                t.column("accountId", .text).notNull()
                t.column("threadId", .text).notNull()
                t.column("sender", .text)
                t.column("toRecipients", .text)
                t.column("cc", .text)
                t.column("bcc", .text)
                t.column("subject", .text)
                t.column("snippet", .text)
                t.column("internalDate", .datetime)
                t.column("sizeEstimate", .integer)
                t.column("hasAttachments", .boolean).notNull().defaults(to: false)
                t.primaryKey(["accountId", "id"])
                t.foreignKey(["accountId", "threadId"], references: "thread",
                             columns: ["accountId", "id"], onDelete: .cascade)
            }
            try db.execute(sql: """
                INSERT INTO message (rowid, id, accountId, threadId, sender, toRecipients, cc, bcc,
                                     subject, snippet, internalDate, sizeEstimate, hasAttachments)
                SELECT rowid, id, accountId, threadId, sender, toRecipients, cc, bcc,
                       subject, snippet, internalDate, sizeEstimate, hasAttachments FROM message_old
                """)

            try db.create(table: "message_body") { t in
                t.column("messageId", .text).notNull()
                t.column("accountId", .text).notNull()
                t.column("html", .text)
                t.column("plain", .text)
                t.column("cachedAt", .datetime).notNull()
                t.column("inlineImagesCheckedAt", .datetime)
                t.primaryKey(["accountId", "messageId"])
                t.foreignKey(["accountId", "messageId"], references: "message",
                             columns: ["accountId", "id"], onDelete: .cascade)
            }
            try db.execute(sql: """
                INSERT INTO message_body (messageId, accountId, html, plain, cachedAt, inlineImagesCheckedAt)
                SELECT b.messageId, m.accountId, b.html, b.plain, b.cachedAt, b.inlineImagesCheckedAt
                FROM message_body_old b JOIN message m ON m.id = b.messageId
                """)

            try db.create(table: "attachment") { t in
                t.column("id", .text).notNull()
                t.column("accountId", .text).notNull()
                t.column("messageId", .text).notNull()
                t.column("filename", .text)
                t.column("mimeType", .text)
                t.column("size", .integer)
                t.column("filePath", .text)
                t.column("downloadedAt", .datetime)
                t.primaryKey(["accountId", "id"])
                t.foreignKey(["accountId", "messageId"], references: "message",
                             columns: ["accountId", "id"], onDelete: .cascade)
            }
            try db.execute(sql: """
                INSERT INTO attachment (id, accountId, messageId, filename, mimeType, size, filePath, downloadedAt)
                SELECT a.id, m.accountId, a.messageId, a.filename, a.mimeType, a.size, a.filePath, a.downloadedAt
                FROM attachment_old a JOIN message m ON m.id = a.messageId
                """)

            // **`ON DELETE SET NULL` becomes CASCADE, and that is a deliberate behaviour change.** A
            // composite foreign key nulls EVERY child column, which cannot work against a NOT NULL
            // `accountId` — and a draft row whose message is gone resolves to nothing anyway, so
            // SET NULL was preserving a row that could never answer the one question this table is
            // asked (`draft(id:)` -> its message). Rows that ALREADY have a null `messageId` are
            // untouched: SQLite does not apply a composite foreign key when any child column is null,
            // which is what keeps the founder's 20 such rows.
            try db.create(table: "draft") { t in
                t.column("id", .text).notNull()
                t.column("accountId", .text).notNull()
                t.column("messageId", .text)
                t.column("threadId", .text)
                t.primaryKey(["accountId", "id"])
                t.foreignKey(["accountId", "messageId"], references: "message",
                             columns: ["accountId", "id"], onDelete: .cascade)
            }
            // LEFT JOIN, unlike its siblings: `messageId` is nullable here, and an inner join would
            // silently drop every draft that has no message yet — 20 of the founder's 22.
            //
            // The `CASE` is not decoration. A draft whose `messageId` points at a message that is NOT
            // there would otherwise be written with a non-null `messageId` and the migrated account,
            // which the composite foreign key DOES enforce — failing the deferred check and aborting
            // the whole migration, so the app cannot open its store on any launch. Degrading it to a
            // message-less draft costs a row's link and keeps the mailbox openable.
            try db.execute(sql: """
                INSERT INTO draft (id, accountId, messageId, threadId)
                SELECT d.id, COALESCE(m.accountId, '\(Account.migratedID)'),
                       CASE WHEN m.id IS NULL THEN NULL ELSE d.messageId END, d.threadId
                FROM draft_old d LEFT JOIN message m ON m.id = d.messageId
                """)

            try db.create(table: "pending_mutation") { t in
                t.primaryKey("id", .text)
                t.column("accountId", .text).notNull()
                t.column("messageId", .text).notNull()
                t.column("addLabels", .text).notNull()
                t.column("removeLabels", .text).notNull()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("createdAt", .datetime).notNull()
                t.column("operation", .text).notNull().defaults(to: "modify")
                t.column("lastAttemptAt", .datetime)
                t.foreignKey(["accountId", "messageId"], references: "message",
                             columns: ["accountId", "id"], onDelete: .cascade)
            }
            // Its own `accountId` is authoritative here rather than the message's: a queued mutation
            // is addressed to the account that will flush it.
            try db.execute(sql: """
                INSERT INTO pending_mutation (id, accountId, messageId, addLabels, removeLabels,
                                              attempts, createdAt, operation, lastAttemptAt)
                SELECT id, accountId, messageId, addLabels, removeLabels,
                       attempts, createdAt, operation, lastAttemptAt FROM pending_mutation_old
                """)

            try db.create(table: "inline_image") { t in
                t.column("messageId", .text).notNull()
                t.column("accountId", .text).notNull()
                t.column("contentId", .text).notNull()
                t.column("mimeType", .text).notNull()
                t.column("filePath", .text).notNull()
                t.primaryKey(["accountId", "messageId", "contentId"])
                t.foreignKey(["accountId", "messageId"], references: "message",
                             columns: ["accountId", "id"], onDelete: .cascade)
            }
            try db.execute(sql: """
                INSERT INTO inline_image (messageId, accountId, contentId, mimeType, filePath)
                SELECT i.messageId, m.accountId, i.contentId, i.mimeType, i.filePath
                FROM inline_image_old i JOIN message m ON m.id = i.messageId
                """)

            // Rebuilt again, one migration after `labelsAreScopedToAnAccount`, because its key was
            // (messageId, labelId) and a messageId is no longer unique on its own.
            try db.create(table: "message_label") { t in
                t.column("messageId", .text).notNull()
                t.column("labelId", .text).notNull()
                t.column("accountId", .text).notNull()
                t.primaryKey(["accountId", "messageId", "labelId"])
                t.foreignKey(["accountId", "messageId"], references: "message",
                             columns: ["accountId", "id"], onDelete: .cascade)
                t.foreignKey(["accountId", "labelId"], references: "label",
                             columns: ["accountId", "id"], onDelete: .cascade)
            }
            try db.execute(sql: """
                INSERT INTO message_label (messageId, labelId, accountId)
                SELECT messageId, labelId, accountId FROM message_label_old
                """)

            for table in ["message_label", "inline_image", "pending_mutation", "draft",
                          "attachment", "message_body", "message", "thread"] {
                try db.drop(table: table + "_old")
            }

            // SQLite does not auto-index a foreign key's child columns (the GRE-182 lesson), and each
            // of these is the hot path of a list, a conversation or a flush.
            // **A composite primary key SILENTLY REMOVES the single-column index everything relied
            // on, and that is the most expensive thing in this migration.** `id TEXT PRIMARY KEY`
            // created a unique index on `id`; `PRIMARY KEY (accountId, id)` creates one on the PAIR,
            // whose LEADING column is now `accountId` — so every `WHERE message.id = ?` and every
            // `JOIN ... ON message_label.messageId = message.id` degraded to a full scan, while
            // staying perfectly correct. Measured by `PerfBudgetTests` over 20,000 messages:
            // `threadSummaries(inLabel:)` went to 143s against a 5s CATASTROPHE budget, and
            // `threadSummariesAllMail` to 153s. Nothing failed; it just stopped being usable.
            //
            // So every table whose key became composite gets its old leading column back as a plain
            // index. They are not redundant with the primary key and must not be "tidied away".
            try db.create(index: "message_on_id", on: "message", columns: ["id"])
            try db.create(index: "thread_on_id", on: "thread", columns: ["id"])
            try db.create(index: "message_body_on_messageId", on: "message_body", columns: ["messageId"])
            try db.create(index: "draft_on_id", on: "draft", columns: ["id"])
            try db.create(index: "inline_image_on_messageId", on: "inline_image", columns: ["messageId"])
            try db.create(index: "message_label_on_messageId", on: "message_label", columns: ["messageId"])

            // TWO indexes on the same pair, and both earn their place. The composite one is the
            // foreign key's child index, which is what makes the CASCADE a lookup rather than a scan.
            // The single-column one is what the ordinary `WHERE threadId = ?` needs: a composite
            // index cannot serve a query that does not constrain its LEADING column, so keeping only
            // the pair turned every conversation load into a full scan of `message`. `IndexPlanTests`
            // caught exactly that.
            try db.create(index: "message_on_account_threadId", on: "message", columns: ["accountId", "threadId"])
            try db.create(index: "message_on_threadId", on: "message", columns: ["threadId"])
            try db.create(index: "message_on_internalDate", on: "message", columns: ["internalDate", "id"])
            try db.create(index: "message_on_accountId", on: "message", columns: ["accountId"])
            try db.create(index: "thread_on_accountId", on: "thread", columns: ["accountId"])
            try db.create(index: "attachment_on_account_messageId", on: "attachment", columns: ["accountId", "messageId"])
            try db.create(index: "attachment_on_messageId", on: "attachment", columns: ["messageId"])
            try db.create(index: "message_label_on_labelId", on: "message_label", columns: ["accountId", "labelId"])

            // Last, and see this migration's own note: the triggers died with the old `message`, so
            // the index has to be rebuilt against the new one or search silently answers from a map
            // of rowids that no longer means anything.
            try db.drop(table: "message_ft")
            try db.create(virtualTable: "message_ft", using: FTS5()) { t in
                t.synchronize(withTable: "message")
                t.column("subject")
                t.column("sender")
                t.column("snippet")
            }
        }
        // GRE-205 step five: a sync cursor belongs to an ACCOUNT.
        //
        // `sync_state` was one row, keyed `id = 1`, holding one `historyId`. That is Gmail's cursor
        // into one mailbox's change log and it means nothing against another account: `history.list`
        // answers a foreign cursor with a 404, which this codebase correctly reads as "resync
        // everything". So with two accounts the second one's every delta would either throw away the
        // first one's cursor or run against it.
        //
        // **Preserving the existing row is the point of the copy.** Losing `historyId` is not data
        // loss, but it forces the next launch to enumerate the founder's entire mailbox rather than
        // ask for changes — slow, and a lot of API calls for nothing.
        migrator.registerMigration("syncStateIsPerAccount") { db in
            try db.rename(table: "sync_state", to: "sync_state_old")
            try db.create(table: "sync_state") { t in
                t.primaryKey("accountId", .text).references("account", onDelete: .cascade)
                t.column("historyId", .text)
                t.column("lastFullSyncAt", .datetime)
                t.column("lastDeltaAt", .datetime)
            }
            // One WHOLE row per account, chosen by `MAX(rowid)`. The old table could in principle hold
            // more than one row (nothing enforced the singleton beyond a hardcoded id), and two rows
            // for one account would violate the new primary key and abort the migration on a store
            // nobody can inspect.
            //
            // Not `SELECT accountId, historyId, MAX(...), MAX(...) GROUP BY accountId`, which is what
            // this first said: SQLite only guarantees bare columns come from the min/max row when
            // there is EXACTLY ONE such aggregate, so with two the `historyId` would come from an
            // arbitrary row while the timestamps came from others — a cursor that never belonged to
            // the row it is filed beside. Picking the row itself keeps the four columns consistent.
            try db.execute(sql: """
                INSERT INTO sync_state (accountId, historyId, lastFullSyncAt, lastDeltaAt)
                SELECT accountId, historyId, lastFullSyncAt, lastDeltaAt FROM sync_state_old
                WHERE rowid IN (SELECT MAX(rowid) FROM sync_state_old GROUP BY accountId)
                """)
            try db.drop(table: "sync_state_old")
        }
        // Progressive sync (2026-09-25): an account's first sync stores only its newest 2,000
        // messages and a background backfill fetches the rest. This stamps when that finished, so a
        // later launch does not re-list a 134,000-message mailbox to discover nothing is missing.
        // Nil means "backfill still owed", which is also the right reading for every row that
        // exists before this migration: one pass confirms nothing is missing and stamps it.
        //
        // `backfillReopenedAt` is when the backfill was last handed back (FR-I2): a pass stamps
        // complete only if no reopen landed at or after its start. `backfillRefresh` asks the next
        // pass to re-fetch stored mail too, after `historyTooOld` (FR-I3). Both added inside this
        // migration, not after it, because this one had not yet run on any real store.
        migrator.registerMigration("addBackfillCompletedAt") { db in
            try db.alter(table: "sync_state") { t in
                t.add(column: "backfillCompletedAt", .datetime)
                t.add(column: "backfillReopenedAt", .datetime)
                t.add(column: "backfillRefresh", .integer).notNull().defaults(to: 0)
            }
        }
        // GRE-384: the Account Added sheet's choices, per account. `categorizedInbox` defaults OFF, so
        // no existing account's Inbox changes (founder decision 2026-09-25). `inboxCategories` defaults
        // to every tab: what turning the toggle on starts from. The literal matches
        // `Account.defaultInboxCategories`, and a test pins that they agree.
        //
        // `setupCompletedAt` is stamped on every account that already has a sync cursor, which is
        // exactly "an account already in use": the founder is asked nothing after the upgrade. A fresh
        // install's `primary` row (inserted by `createAccount` before anyone signs in) has no cursor, so
        // its first sign-in still gets the sheet.
        migrator.registerMigration("addAccountInboxLayout") { db in
            try db.alter(table: "account") { t in
                t.add(column: "nickname", .text)
                t.add(column: "categorizedInbox", .boolean).notNull().defaults(to: false)
                t.add(column: "inboxCategories", .text).notNull().defaults(to: "social,promotions,updates,forums")
                t.add(column: "setupCompletedAt", .datetime)
            }
            try db.execute(sql: "UPDATE account SET setupCompletedAt = ? WHERE id IN (SELECT accountId FROM sync_state)",
                           arguments: [Date()])
        }
        // Reply headers (app/reply-headers-design.md): additive, so no row is rewritten.
        migrator.registerMigration("addReplyHeaders") { db in
            try db.alter(table: "message") { t in
                t.add(column: "messageIdHeader", .text)
                t.add(column: "referencesHeader", .text)
                t.add(column: "replyToHeader", .text)
            }
        }
        // GRE-383 services (app/contacts-calendar-design.md): additive; every existing account starts
        // with no services and no recorded grant; Settings > Accounts turns them on.
        // servicesPromptDismissedAt is unused since the Connect banner was removed (founder, 2026-11-04).
        migrator.registerMigration("addAccountServices") { db in
            try db.alter(table: "account") { t in
                t.add(column: "enabledServices", .text).notNull().defaults(to: "")
                t.add(column: "grantedScopes", .text).notNull().defaults(to: "")
                t.add(column: "servicesPromptDismissedAt", .datetime)
            }
        }
        // GRE-381: the Google contacts cache. One row per (person, address); the token row says where each
        // source's incremental sync stands. Both go with the account, and when Contacts is switched off.
        migrator.registerMigration("addContacts") { db in
            try db.create(table: "contact") { t in
                t.column("accountId", .text).notNull().references("account", onDelete: .cascade)
                t.column("source", .text).notNull()
                t.column("resourceName", .text).notNull()
                t.column("address", .text).notNull()
                t.column("name", .text)
                t.column("photoURL", .text)
                t.primaryKey(["accountId", "source", "resourceName", "address"])
            }
            try db.create(index: "contact_on_address", on: "contact", columns: ["address"])
            try db.create(table: "contact_sync") { t in
                t.column("accountId", .text).notNull().references("account", onDelete: .cascade)
                t.column("source", .text).notNull()
                t.column("syncToken", .text)
                t.column("refreshedAt", .datetime)
                t.primaryKey(["accountId", "source"])
            }
        }
        // GRE-382: an invitation's .ics, kept with the body it came in, and its UID and SEQUENCE for
        // "Updated". calendarCheckedAt: when a fetch last looked (NULL = cached before this; see
        // MessageBody.needsCalendarCheck). Additive only: no existing row changes.
        migrator.registerMigration("addCalendarInvites") { db in
            try db.alter(table: "message_body") { t in
                t.add(column: "calendar", .text)
                t.add(column: "calendarUID", .text)
                t.add(column: "calendarSequence", .integer)
                t.add(column: "calendarCheckedAt", .datetime)
            }
            try db.create(index: "message_body_on_calendarUID", on: "message_body",
                          columns: ["accountId", "calendarUID"], condition: Column("calendarUID") != nil)
        }
        // GRE-574 (app/gre-574-unsubscribe-design.md): the sender's List-Unsubscribe and
        // List-Unsubscribe-Post. Additive, so no row is rewritten; existing mail reads NULL ("never
        // captured") and fills in as it re-syncs or is opened.
        migrator.registerMigration("addListUnsubscribe") { db in
            try db.alter(table: "message") { t in
                t.add(column: "listUnsubscribeHeader", .text)
                t.add(column: "listUnsubscribePostHeader", .text)
            }
        }
        // Security review L2: whether Gmail confirmed the From domain. Additive; existing mail reads NULL
        // ("never captured") and fills in as it re-syncs or is opened.
        migrator.registerMigration("addSenderAuthenticated") { db in
            try db.alter(table: "message") { t in t.add(column: "senderAuthenticated", .boolean) }
        }
        // Security review 2026-12-18 #7.4: each queued send and change carries a MAC
        // (`QueueSigner`). A row without one (an older build's, or a program's) is never sent or
        // applied on its own: a send waits for the user's OK, a change is removed and reported.
        migrator.registerMigration("addQueueMac") { db in
            try db.alter(table: "send_outbox") { t in t.add(column: "mac", .text) }
            try db.alter(table: "pending_mutation") { t in t.add(column: "mac", .text) }
        }
        // Fix round 2026-12-20 (L10): the first signing commit (1107b283, dev Macs only) kept a marker
        // table under the same migration name. Nothing reads it; it goes.
        migrator.registerMigration("dropQueueLegacySign") { db in
            try db.execute(sql: "DROP TABLE IF EXISTS queue_legacy_sign")
        }
        return migrator
    }
}

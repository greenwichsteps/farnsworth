import Foundation
import GRDB

/// How far a thread-level label application reaches when turning a label ON.
///
/// Only the ON direction has a choice: turning OFF must always clear every message, because thread
/// state is a union and one survivor keeps the thread labeled.
public enum ThreadLabelScope: Sendable {
    /// Every message in the thread.
    case allMessages
    /// Just the newest. Enough to make the thread read as labeled, and what Gmail produces for STARRED.
    case newestMessage
}

/// What a label write actually did to ONE message: the labels it added that were not already there,
/// and the ones it removed that were.
///
/// This exists rather than a bare id list because an inverse has to be narrowed twice, not once
/// (GRE-414 review, C1). Narrowing to the messages that changed is not enough. "Move to Inbox" is
/// `add INBOX, remove [SPAM, TRASH]`, and reversing it by swapping those two lists writes SPAM and
/// TRASH onto an ordinary archived message that never carried either. The SPAM half is live-verified
/// to stick in Gmail, so undoing a move to the Inbox would have filed the mail as spam and trashed
/// it. Only the per-message delta can be reversed exactly.
public struct MessageLabelDelta: Equatable, Sendable {
    /// Which account's message this is (GRE-205); see `MessageRef`.
    public let accountId: String
    public let messageID: String
    public let added: [String]
    public let removed: [String]
    public init(accountId: String, messageID: String, added: [String], removed: [String]) {
        self.accountId = accountId
        self.messageID = messageID
        self.added = added
        self.removed = removed
    }
    /// A write that changed nothing, which is what a thread-level label change does to most of the
    /// messages it touches.
    public var isEmpty: Bool { added.isEmpty && removed.isEmpty }
}

/// The outcome of a thread-level toggle: which way it went, and exactly which messages moved.
///
/// The ids come from inside the write transaction. Reading them afterwards, by comparing the label
/// before and after from the caller, reopens the window GRE-267 closed: two rapid toggles interleave
/// and the second one's "before" is already the first one's "after" (GRE-414 review, I3).
public struct LabelToggle: Equatable, Sendable {
    /// True when the thread now carries the label.
    public let turnedOn: Bool
    /// Exactly the messages whose label set changed.
    public let changed: [String]
    public init(turnedOn: Bool, changed: [String]) {
        self.turnedOn = turnedOn
        self.changed = changed
    }
}

extension MailStore {
    /// Signs the row (`QueueSigner`): only a signed change is ever applied. Its id is saved in the
    /// ledger before the row is written; if that save fails this throws and nothing is written.
    public func enqueueMutation(_ m: PendingMutation) async throws {
        var m = m
        m.createdAt = QueueSigner.stored(m.createdAt)
        m.mac = queueSigner.mac(for: m)
        try queueSigner.registerDurably([(m.id, QueueLedgerRow(accountId: m.accountId, messageId: m.messageId))])
        do {
            try await queueWrite { [m] db in try m.insert(db) }
        } catch {
            queueSigner.revoke([m.id]); queueSigner.persistSoon()
            throw error
        }
    }
    /// The queue, in the order `MutationFlusher` must send it.
    ///
    /// `rowid` breaks ties, and that is the point (GRE-455). `createdAt` is stored to the millisecond,
    /// so two mutations queued in the same millisecond had no defined order. For different messages that
    /// is harmless; for two OPPOSING mutations on the same message (add STARRED then remove STARRED)
    /// Gmail could receive them backwards and settle in the wrong state, which GRE-290's authoritative
    /// ingest would then push back into the store as though the user had asked for it.
    ///
    /// `toggleLabel` decides direction inside the write transaction, so two toggles landing in one
    /// millisecond is unlikely rather than impossible. Inferred from the code, never reproduced.
    /// Scoped to an account (GRE-205). This is the QUEUE a flusher drains and sends to Gmail, so
    /// unqualified it hands one account's triage to another account's credentials — an archive on
    /// mailbox B applied to mailbox A, silently. Defaulted, so every existing caller is unchanged
    /// while there is one account.
    ///
    /// Only rows Farnsworth signed (`applicableMutations`): this is what `MutationFlusher` applies, so
    /// a row another program inserted (a `trash`, say) is never sent to Gmail. Such a row is removed
    /// and the user told (`QueueNotice.changesNotSent`).
    public func pendingMutations(accountId: String = Account.migratedID) async throws -> [PendingMutation] {
        let rows = try await dbWriter.read { db in
            try PendingMutation.filter(Column("accountId") == accountId)
                .order(Column("createdAt"), Column("rowid")).fetchAll(db)
        }
        return try await applicableMutations(rows)
    }
    /// Scoped to an account (GRE-205). This is the set `SyncEngine.ingest` subtracts before writing
    /// authoritative labels.
    ///
    /// Unqualified it returns the UNION, which is a superset — so it over-protects and cannot
    /// under-protect. An earlier version of this comment claimed it would also fail to protect its
    /// own account, which is not true and is worth correcting: the real under-protection comes from
    /// `enqueue` filing a mutation under the wrong account when ids collide, which is the documented
    /// residual, not from this read. Scoped anyway, because over-protecting means declining to write
    /// authoritative labels for mail that has no pending change.
    public func pendingMutationMessageIDs(accountId: String = Account.migratedID) async throws -> Set<String> {
        try await dbWriter.read { db in
            Set(try String.fetchAll(db, sql: "SELECT DISTINCT messageId FROM pending_mutation WHERE accountId = ?",
                                    arguments: [accountId]))
        }
    }
    /// Leaves the ledger too (`QueueSigner`), so the row cannot be put back and applied again: in
    /// the same write as the delete (fix round L7), so a delete that fails leaves the change queued.
    public func deleteMutation(id: String) async throws {
        let signer = queueSigner
        try await dbWriter.write { db in
            _ = try PendingMutation.deleteOne(db, key: id)
            signer.revoke([id])
        }
        signer.persistSoon()
    }
    public func bumpAttempts(id: String) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE pending_mutation SET attempts = attempts + 1 WHERE id = ?", arguments: [id])
        }
    }
    /// Record a retryable flush failure: set attempts + stamp `lastAttemptAt`, which drives the backoff
    /// window in `MutationFlusher` (so a persistently-failing mutation isn't retried on every flush).
    public func recordMutationFailure(id: String, attempts: Int, lastAttemptAt: Date) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE pending_mutation SET attempts = ?, lastAttemptAt = ? WHERE id = ?",
                           arguments: [attempts, lastAttemptAt, id])
        }
    }

    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). `accountId` is the
    /// caller's own, not a guess, so the before-set, the writes and the delta all stay inside that one
    /// account even when another account holds a message sharing this bare id. Returns what it
    /// actually changed, which is the only thing that can be reversed exactly. Read inside the write
    /// transaction, so it describes this write and not a racing neighbour.
    ///
    /// Gmail's SPAM/TRASH exclusivity is applied here (`displaced(adding:from:)`, GRE-527), so every
    /// label route inherits it: Report Spam, Move to Spam, and every undo that writes one of them back.
    @discardableResult
    public func applyLabelChange(messageID: String, accountId: String, add: [String], remove askedRemove: [String]) async throws -> MessageLabelDelta {
        try await queueWrite { db in
            let before = Set(try String.fetchAll(db, sql: "SELECT labelId FROM message_label WHERE messageId = ? AND accountId = ?",
                                                 arguments: [messageID, accountId]))
            let remove = askedRemove + MailStore.displaced(adding: add, from: before)
                .filter { !askedRemove.contains($0) }
            for l in add { try MailStore.link(l, to: messageID, accountId: accountId, in: db) }
            for l in remove { try MailStore.unlink(l, from: messageID, accountId: accountId, in: db) }
            try MailStore.enqueue(messageID: messageID, accountId: accountId, add: add, remove: remove, signer: self.queueSigner, in: db)
            return MessageLabelDelta(accountId: accountId, messageID: messageID,
                                     added: add.filter { !before.contains($0) },
                                     removed: remove.filter { before.contains($0) })
        }
    }

    /// The labels Gmail itself takes off when `adding` lands on a message holding `before`: SPAM and
    /// TRASH exclude each other, whichever route adds one (GRE-527).
    ///
    /// Probed live on the founder's account, 2026-09-28, on one genuine spam message: `messages.trash`
    /// left TRASH without SPAM, `modify(+SPAM)` on the trashed message left SPAM without TRASH, and
    /// `modify(+TRASH)` left TRASH without SPAM. A local write that kept the displaced label disagreed
    /// with Gmail until the next sync, and worse, its delta claimed nothing was taken, so ⌘Z restored
    /// nothing and the sync then stranded the mail in All Mail with no labels (the 2026-09-28 incident
    /// for trash-from-Spam; the same shape for Report Spam in Trash).
    ///
    /// Only labels actually present are returned, so the queued remove names only what was taken and a
    /// permanent rejection's revert cannot add a label the message never had.
    static func displaced(adding: [String], from before: Set<String>) -> [String] {
        var out: [String] = []
        if adding.contains("SPAM"), before.contains("TRASH") { out.append("TRASH") }
        if adding.contains("TRASH"), before.contains("SPAM") { out.append("SPAM") }
        return out
    }

    /// Local-only inverse of a change that added `add` and removed `remove`. Does NOT enqueue.
    ///
    /// A label in `remove` is only put back if its row still EXISTS. `message_label.labelId` is a NOT
    /// NULL FK, so restoring one whose label has since been deleted throws SQLite 19, and this runs
    /// inside `MutationFlusher`'s permanent-failure catch: the throw skipped `deleteMutation`, left
    /// the row with no attempts bump and no `lastAttemptAt`, and every later flush aborted on the same
    /// entry. One poisoned queue head silently stopped EVERY subsequent triage action from reaching
    /// Gmail, with `LiveFlush`'s `try?` swallowing it (GRE-485 review, C1). Reachable since labels
    /// started being deleted: queue a move out of a label while offline, delete that label in Gmail,
    /// come back.
    ///
    /// Skipping is also the right answer on the merits. The label is gone from Gmail, so there is
    /// nothing to restore the message to.
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): the known-labels set is
    /// this account's own (the bare form read every account's labels, which only mattered once a
    /// second account's label could be confused for this one's), and both writes stay inside
    /// `accountId`.
    public func revertLabelChange(messageID: String, accountId: String, add: [String], remove: [String]) async throws {
        try await dbWriter.write { db in
            let known = Set(try String.fetchAll(db, sql: "SELECT id FROM label WHERE accountId = ?", arguments: [accountId]))
            for l in add { try MailStore.unlink(l, from: messageID, accountId: accountId, in: db) }
            for l in remove where known.contains(l) {
                try MailStore.link(l, to: messageID, accountId: accountId, in: db)
            }
        }
    }

    /// Message-level counterpart of `toggleLabel(threadID:accountId:labelID:)`, for the per-message star
    /// in the conversation view. Gmail's `STARRED` is a per-MESSAGE label and Gmail desktop exposes both
    /// levels -- a thread star in the list, an individual star on each message inside a conversation.
    ///
    /// Direction is decided inside the same write transaction that applies it, exactly like the
    /// thread-level version, so concurrent toggles serialize rather than racing on a stale read.
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): the EXISTS check, the write
    /// and the queue entry all stay inside `accountId`, so a colliding message in another account
    /// cannot decide which direction this toggles, or receive the write.
    @discardableResult
    ///
    /// **Not for SPAM or TRASH** (review 2026-09-28, S2): Gmail keeps those mutually exclusive
    /// (`displaced`), and a toggle reports only the messages that flipped, so an undo could never put
    /// back the label Gmail took. Use `applyLabelChange` or `trash`, which model it.
    public func toggleLabel(messageID: String, accountId: String, labelID: String) async throws -> Bool {
        assert(labelID != "SPAM" && labelID != "TRASH", "toggleLabel cannot model SPAM/TRASH exclusivity")
        return try await queueWrite { db in
            let present = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM message_label WHERE messageId = ? AND labelId = ? AND accountId = ?)
                """, arguments: [messageID, labelID, accountId]) ?? false
            let turnOn = !present
            if turnOn {
                try MailStore.link(labelID, to: messageID, accountId: accountId, in: db)
            } else {
                try MailStore.unlink(labelID, from: messageID, accountId: accountId, in: db)
            }
            try MailStore.enqueue(messageID: messageID, accountId: accountId, add: turnOn ? [labelID] : [],
                                  remove: turnOn ? [] : [labelID], signer: self.queueSigner, in: db)
            return turnOn
        }
    }

    /// Flip a label across a whole thread, deciding the DIRECTION inside the same write transaction
    /// that applies it. Returns which way it went AND the messages it moved, both read from inside
    /// that transaction, so an undo can be built without a second look at the store.
    ///
    /// This is the reason it exists rather than the caller computing `add:`/`remove:` itself. A caller
    /// that reads the current state first and then calls `applyLabelChange` has a window between the
    /// read and the write: two rapid toggles can both observe the pre-mutation value, both fire the
    /// same direction, and the user's second press is lost. The app used to close that window with a
    /// coordinator-level in-flight guard that DROPPED the second press — which fixed the corruption but
    /// made rapid toggling feel dead. Deciding in-transaction removes the race instead: SQLite admits
    /// one writer at a time, so concurrent toggles serialize and each necessarily sees its predecessor.
    ///
    /// Thread-level state is a UNION over the thread's VISIBLE messages, matching what the row
    /// displays: the thread counts as labeled when any message the row unions over carries it. That
    /// used to be every message, and `summariesViaSQL` stopped counting trashed ones in GRE-484, so
    /// reading the union over all of them now answers a question the row is not asking.
    ///
    /// That union is why the two directions are ASYMMETRIC, and the asymmetry is deliberate — do not
    /// "fix" it. Turning OFF must sweep every message, because one survivor keeps the thread labeled.
    /// Turning ON needs only `turnOnScope`'s worth: `.newestMessage` is enough to make the thread read
    /// as labeled everywhere, and for STARRED it is what Gmail itself produces. Verified against the
    /// live account 2026-09-10 — starring the OLDER of a two-message thread returned the whole thread
    /// from `is:starred` while its sibling carried no `STARRED` label. Labelling all N would be N
    /// `messages.modify` calls for the same result, and would render N filled stars in the
    /// conversation view where a Gmail-starred thread shows one.
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): the thread's messages, the
    /// visibility check, the `carrying` join and every write are all narrowed to `accountId`, so a
    /// second account's same-named thread cannot supply a message this toggles or a label that decides
    /// its direction.
    @discardableResult
    public func toggleLabel(threadID: String, accountId: String, labelID: String,
                            turnOnScope: ThreadLabelScope = .allMessages,
                            showingTrash: Bool = false) async throws -> LabelToggle {
        // Not for SPAM or TRASH, for the reason on the message-level form (S2).
        assert(labelID != "SPAM" && labelID != "TRASH", "toggleLabel cannot model SPAM/TRASH exclusivity")
        return try await queueWrite { db in
            let all = try String.fetchAll(db, sql: "SELECT id FROM message WHERE threadId = ? AND accountId = ?",
                                          arguments: [threadID, accountId])
            let visible = try Self.visibleMessageIDs(db, threadID: threadID, accountId: accountId, showingTrash: showingTrash)
            let carrying = Set(try String.fetchAll(db, sql: """
                SELECT ml.messageId FROM message_label ml
                JOIN message m ON m.id = ml.messageId AND ml.accountId = m.accountId
                WHERE m.threadId = ? AND m.accountId = ? AND ml.labelId = ?
                """, arguments: [threadID, accountId, labelID]))
            let present = !carrying.intersection(visible).isEmpty
            let turnOn = !present
            let targets = turnOn && turnOnScope == .newestMessage ? Array(visible.prefix(1)) : all
            var changed: [String] = []
            for id in targets {
                if turnOn {
                    try MailStore.link(labelID, to: id, accountId: accountId, in: db)
                } else {
                    try MailStore.unlink(labelID, from: id, accountId: accountId, in: db)
                }
                try MailStore.enqueue(messageID: id, accountId: accountId, add: turnOn ? [labelID] : [],
                                      remove: turnOn ? [] : [labelID], signer: self.queueSigner, in: db)
                if carrying.contains(id) != turnOn { changed.append(id) }
            }
            return LabelToggle(turnedOn: turnOn, changed: changed)
        }
    }

    /// The thread's messages, newest first, as the ROW on screen sees them.
    ///
    /// A thread-level label has to land on a message the row unions over, or it is written, is correct
    /// in Gmail, and shows nothing. Since GRE-484 that union excludes trashed messages, so plain
    /// "newest" put a thread star on a trashed draft whenever one was the latest message and the row
    /// stayed hollow (founder, 2026-09-22). The Trash mailbox inverts the rule rather than relaxing
    /// it: Trash lists a thread BECAUSE a message is trashed, so there the row unions over exactly the
    /// trashed ones and a star written to a live sibling would be the same invisible write
    /// (GRE-414 review, I2).
    ///
    /// The fallback keeps a thread with nothing visible working instead of silently doing nothing.
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): both queries are narrowed
    /// to `accountId`, so a second account's same-named thread cannot contribute a message to this
    /// thread's visible set, or have one of its trashed messages decide this thread's visibility.
    static func visibleMessageIDs(_ db: Database, threadID: String, accountId: String, showingTrash: Bool) throws -> [String] {
        let all = try String.fetchAll(db, sql: """
            SELECT id FROM message WHERE threadId = ? AND accountId = ? ORDER BY internalDate DESC, id DESC
            """, arguments: [threadID, accountId])
        let trashed = Set(try String.fetchAll(db, sql: """
            SELECT ml.messageId FROM message_label ml
            JOIN message m ON m.id = ml.messageId AND ml.accountId = m.accountId
            WHERE m.threadId = ? AND m.accountId = ? AND ml.labelId = 'TRASH'
            """, arguments: [threadID, accountId]))
        let visible = all.filter { trashed.contains($0) == showingTrash }
        return visible.isEmpty ? all : visible
    }

    /// Returns a delta per message this actually CHANGED, which is what makes an exact undo possible
    /// (GRE-414).
    ///
    /// A thread-level write is not uniform across its messages: archiving removes INBOX from all of
    /// them, but a trashed draft in that thread never had INBOX, and a message already archived does
    /// not change either. Reversing the write against the whole thread therefore ADDS a label to
    /// messages that never carried it. The founder undid an archive and watched trashed drafts
    /// return to the Inbox with it (2026-09-22).
    ///
    /// "Changed" means the message's label set differs afterwards, so a no-op write is reported as
    /// what it is.
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): iterates only
    /// `accountId`'s own messages in this thread and applies the message-level scoped form to each.
    @discardableResult
    public func applyLabelChange(threadID: String, accountId: String, add: [String], remove: [String]) async throws -> [MessageLabelDelta] {
        try await queueBatch {
            var changed: [MessageLabelDelta] = []
            for m in try await messages(inThread: threadID, accountId: accountId) {
                let delta = try await applyLabelChange(messageID: m.id, accountId: accountId, add: add, remove: remove)
                if !delta.isEmpty { changed.append(delta) }
            }
            return changed
        }
    }

    /// Star a conversation the way Gmail does: ONE label, on the newest message (GRE-434).
    ///
    /// `applyLabelChange(threadID:)` writes the label to EVERY message, which is right for a user label
    /// (that is how Gmail labels a thread) and wrong for STARRED. GRE-427 verified against the live
    /// account that Gmail's thread star is a UNION: one starred message makes `is:starred` return the
    /// whole thread, and starring in Gmail writes exactly one label. So dragging a thread onto Starred
    /// used to write N labels and fire N `messages.modify` calls, and the conversation then showed N
    /// filled stars where the row star produces one.
    ///
    /// Idempotent, which is what makes it safe for a drag: a thread the row already draws as starred is
    /// left completely alone, so dropping an already-starred thread does not add a second one. "Already
    /// starred" means the VISIBLE messages, matching what the row unions over, so a thread starred only
    /// on a trashed message does take a star the user can see.
    ///
    /// Deliberately NOT a general scoped `applyLabelChange`. Union semantics are specific to STARRED;
    /// giving every label an opt-in "newest only" mode would invite using it where Gmail expects the
    /// label on each message.
    /// Returns the message it starred, or nil when the thread was already starred or holds nothing.
    /// The caller needs the id, not a yes or no: it is what makes the drop undoable (GRE-414).
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): the visible set and the
    /// `starred` join both stay inside `accountId`, so a second account's same-named thread cannot
    /// supply a star that makes this thread read as already starred, or receive the write.
    @discardableResult
    public func starThread(_ threadID: String, accountId: String, showingTrash: Bool = false) async throws -> String? {
        try await queueWrite { db in
            let visible = try Self.visibleMessageIDs(db, threadID: threadID, accountId: accountId, showingTrash: showingTrash)
            let starred = Set(try String.fetchAll(db, sql: """
                SELECT ml.messageId FROM message_label ml
                JOIN message m ON m.id = ml.messageId AND ml.accountId = m.accountId
                WHERE m.threadId = ? AND m.accountId = ? AND ml.labelId = 'STARRED'
                """, arguments: [threadID, accountId]))
            guard starred.intersection(visible).isEmpty, let newest = visible.first else { return nil }
            try MailStore.link("STARRED", to: newest, accountId: accountId, in: db)
            try MailStore.enqueue(messageID: newest, accountId: accountId, add: ["STARRED"], remove: [], signer: self.queueSigner, in: db)
            return newest
        }
    }

    /// Move a thread to an inbox category (GRE-219). Gmail enforces one category per message, so on the
    /// server adding the target `CATEGORY_*` is sufficient; we also remove the other four (harmless
    /// server no-ops for absent ones) so the local category tabs update immediately. Works uniformly for
    /// Primary (`CATEGORY_PERSONAL`), since the Primary tab is "in inbox, none of the other four". Rides
    /// the optimistic `applyLabelChange` path (local apply + queued `pending_mutation`, flushed by
    /// `MutationFlusher`). Live-probed 2026-08-28: the `CATEGORY_*` add is accepted by `messages.modify`
    /// and sticks (refuting the earlier GRE-374 "rejects" assumption). The target category label must be
    /// present locally (FK); production always syncs all five system category labels.
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone).
    @discardableResult
    public func recategorize(threadID: String, accountId: String, to category: MailCategory) async throws -> [MessageLabelDelta] {
        let target = category.labelID
        let others = MailCategory.allCases.map(\.labelID).filter { $0 != target }
        return try await applyLabelChange(threadID: threadID, accountId: accountId, add: [target], remove: others)
    }

    /// The message-level twin of `recategorize(threadID:accountId:to:)` (GRE-448): moves one message
    /// between inbox category tabs and queues one mutation for it, leaving its siblings where they are.
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone).
    @discardableResult
    public func recategorize(messageID: String, accountId: String, to category: MailCategory) async throws -> MessageLabelDelta {
        let target = category.labelID
        let others = MailCategory.allCases.map(\.labelID).filter { $0 != target }
        return try await applyLabelChange(messageID: messageID, accountId: accountId, add: [target], remove: others)
    }

    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone).
    public func archive(messageID: String, accountId: String) async throws {
        try await applyLabelChange(messageID: messageID, accountId: accountId, add: [], remove: ["INBOX"])
    }
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone).
    public func setStarred(messageID: String, accountId: String, _ starred: Bool) async throws {
        try await applyLabelChange(messageID: messageID, accountId: accountId,
                                   add: starred ? ["STARRED"] : [], remove: starred ? [] : ["STARRED"])
    }
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone).
    public func setRead(messageID: String, accountId: String, _ read: Bool) async throws {
        try await applyLabelChange(messageID: messageID, accountId: accountId,
                                   add: read ? [] : ["UNREAD"], remove: read ? ["UNREAD"] : [])
    }
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone).
    public func addLabel(_ labelID: String, toMessage messageID: String, accountId: String) async throws {
        try await applyLabelChange(messageID: messageID, accountId: accountId, add: [labelID], remove: [])
    }
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone).
    public func removeLabel(_ labelID: String, fromMessage messageID: String, accountId: String) async throws {
        try await applyLabelChange(messageID: messageID, accountId: accountId, add: [], remove: [labelID])
    }

    /// Returns what it actually did, so an undo can put back exactly that and no more.
    ///
    /// The `removed` half is why: undoing a trash used to go through `untrash(messageID:)`, which files
    /// the message in the Inbox. For an ARCHIVED conversation that is a place it has never been, and
    /// since the INBOX add started reaching the wire (2026-09-22) it is a place Gmail would put it too
    /// (GRE-414 review, I5). The `added` half is the same discipline one step on: the write is
    /// unconditional, but on an ALREADY trashed message it changes nothing, and an undo armed from a
    /// claimed change would untrash with nothing to restore and strand it with no labels at all.
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): the before-set and both
    /// writes stay inside `accountId`, and the delta names it directly rather than guessing from the
    /// message.
    ///
    /// **SPAM comes off too, because Gmail takes it off** (GRE-523 incident, 2026-09-28). A message is
    /// never in both, so `messages.trash` on a spam message leaves it TRASH without SPAM. Leaving SPAM
    /// on here made the delta claim the trash took nothing from a spam message; ⌘Z then restored
    /// nothing, `messages.untrash` restored nothing, and the next sync brought down Gmail's copy with
    /// no labels at all, so three conversations fell out of Spam and Trash into All Mail. Reported in
    /// `removed` only when it was there, like INBOX, so the undo returns SPAM and nothing else.
    @discardableResult
    public func trash(messageID: String, accountId: String) async throws -> MessageLabelDelta {
        try await queueWrite { db in
            let before = Set(try String.fetchAll(db, sql: "SELECT labelId FROM message_label WHERE messageId = ? AND accountId = ?",
                                                 arguments: [messageID, accountId]))
            // SPAM comes off through the same rule every label route uses (`displaced`, GRE-527), named
            // only when it was there: `remove` is what a permanent rejection reverts.
            let displaced = MailStore.displaced(adding: ["TRASH"], from: before)
            try MailStore.link("TRASH", to: messageID, accountId: accountId, in: db)
            try MailStore.unlink("INBOX", from: messageID, accountId: accountId, in: db)
            for l in displaced { try MailStore.unlink(l, from: messageID, accountId: accountId, in: db) }
            try MailStore.enqueue(messageID: messageID, accountId: accountId, add: ["TRASH"],
                                  remove: ["INBOX"] + displaced, operation: "trash", signer: self.queueSigner, in: db)
            return MessageLabelDelta(accountId: accountId, messageID: messageID,
                                     added: before.contains("TRASH") ? [] : ["TRASH"],
                                     removed: (before.contains("INBOX") ? ["INBOX"] : []) + displaced)
        }
    }
    /// Restore a message from the Trash.
    ///
    /// The INBOX add REACHES THE WIRE, and must. Gmail's `messages.untrash` removes TRASH and does
    /// not restore INBOX: verified against the live account on 2026-09-22, where a put-back message
    /// came back carrying no labels at all and was reachable only through All Mail. This file used to
    /// claim the opposite ("restores whatever labels the message carried before it was trashed, so
    /// addLabelIDs never reaches the wire"), which is what let Put Back strand a message with no
    /// folder. `MutationFlusher` now applies the add after the untrash.
    ///
    /// It is wrong for a DRAFT, which never had INBOX for `trash` to remove, and putting one there is
    /// visible for as long as it takes the next sync to correct it. A restored draft belongs in Drafts
    /// (GRE-481). SENT is deliberately NOT treated the same way: a self-addressed message genuinely
    /// carries both labels, so skipping the add there would strand it out of the Inbox until a sync.
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): the draft check is narrowed
    /// to `accountId`, so a second account's colliding message cannot decide which labels this restore
    /// puts back.
    @discardableResult
    public func untrash(messageID: String, accountId: String) async throws -> Bool {
        let isDraft = try await dbWriter.read { db in
            try MessageLabel.filter(Column("messageId") == messageID && Column("labelId") == "DRAFT"
                                     && Column("accountId") == accountId)
                .fetchCount(db) > 0
        }
        return try await untrash(messageID: messageID, accountId: accountId, restoring: isDraft ? [] : ["INBOX"])
    }

    /// Put a message back with exactly the labels named, rather than with the INBOX guess an undo
    /// would otherwise have to make.
    ///
    /// This is what an undo uses: it knows what the trash took away, so it does not have to guess.
    /// `restoring` is empty for an archived message, and the flusher sends no `messages.modify` for an
    /// empty add, so the message returns to All Mail on the wire as well as locally.
    /// Returns whether the message was in the Trash at all, which is what tells a caller a put-back on
    /// an untrashed message changed nothing and has nothing to reverse.
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): the trashed check and
    /// every write stay inside `accountId`.
    @discardableResult
    public func untrash(messageID: String, accountId: String, restoring labels: [String]) async throws -> Bool {
        try await queueWrite { db in
            let wasTrashed = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM message_label WHERE messageId = ? AND labelId = 'TRASH' AND accountId = ?)
                """, arguments: [messageID, accountId]) ?? false
            for l in labels { try MailStore.link(l, to: messageID, accountId: accountId, in: db) }
            try MailStore.unlink("TRASH", from: messageID, accountId: accountId, in: db)
            try MailStore.enqueue(messageID: messageID, accountId: accountId, add: labels, remove: ["TRASH"],
                                  operation: "untrash", signer: self.queueSigner, in: db)
            return wasTrashed
        }
    }

    /// Thread-level trash/untrash: apply the message-level op to every message in the thread
    /// (mirrors `applyLabelChange(threadID:accountId:)`). Each message enqueues its own
    /// `pending_mutation`. Returns a delta per message actually trashed, i.e. those that were not
    /// already (GRE-414). Undoing a thread trash must not restore a message that was in the Trash
    /// before the user touched it, and must not file an archived one in the Inbox, which is why the
    /// delta carries what the trash TOOK rather than just an id.
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): iterates only
    /// `accountId`'s own messages in this thread, reads each one's own labels, and trashes through the
    /// message-level scoped form.
    @discardableResult
    public func trash(threadID: String, accountId: String) async throws -> [MessageLabelDelta] {
        try await queueBatch {
            var changed: [MessageLabelDelta] = []
            for m in try await messages(inThread: threadID, accountId: accountId) {
                let before = try await labelIDs(forMessage: m.id, accountId: accountId)
                guard !before.contains("TRASH") else { continue }
                changed.append(try await trash(messageID: m.id, accountId: accountId))
            }
            return changed
        }
    }
    /// Restore a conversation from the Trash: only the messages that are ACTUALLY trashed (GRE-481).
    ///
    /// Unlike `trash(threadID:accountId:)`, which deliberately trashes every message because the user
    /// asked for the whole conversation to go, restoring must not touch a sibling that never left. A
    /// blanket loop queued a `messages.untrash` per message, which Gmail no-ops for untrashed ones, and
    /// upserted INBOX on each of them locally, so restoring one trashed draft could rewrite labels on
    /// messages the user never trashed.
    ///
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone): the trashed set, the
    /// thread's messages and the restore itself all stay inside `accountId`.
    @discardableResult
    public func untrash(threadID: String, accountId: String) async throws -> [String] {
        try await queueBatch {
            let trashed = try await messageIDs(inThread: threadID, accountId: accountId, withLabel: "TRASH")
            var changed: [String] = []
            for m in try await messages(inThread: threadID, accountId: accountId) where trashed.contains(m.id) {
                try await untrash(messageID: m.id, accountId: accountId)
                changed.append(m.id)
            }
            return changed
        }
    }
}

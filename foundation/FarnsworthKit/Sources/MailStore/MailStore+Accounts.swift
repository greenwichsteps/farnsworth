import Foundation
import GRDB

/// The accounts whose mail this store holds (GRE-205).
///
/// Deliberately small. Nothing here scopes a query yet: step one gives every row an owner and changes
/// no behaviour, so that the migration is provably safe on the founder's live store before anything
/// starts filtering on it.
extension MailStore {
    /// In the order the sidebar should show them, then by when they were added, so two accounts that
    /// share a sort index never swap places between launches.
    public func accounts() async throws -> [Account] {
        try await dbWriter.read { db in
            try Account.order(Column("sortIndex"), Column("addedAt"), Column("id")).fetchAll(db)
        }
    }

    public func account(id: String) async throws -> Account? {
        try await dbWriter.read { db in try Account.fetchOne(db, key: id) }
    }

    /// **The conflict target is named, and a bare `account.upsert(db)` is a live defect here.**
    ///
    /// GRDB's untargeted upsert emits `ON CONFLICT DO UPDATE` with no target, which SQLite applies to
    /// ANY unique constraint — including `account_on_email`. Measured: inserting a second account
    /// carrying an address a different row already holds does not fail. It silently UPDATES that
    /// other row with this one's columns, creates nothing, and throws nothing, so one account quietly
    /// takes another's settings. The unique index meant to be a backstop became a worse bug than the
    /// one it was added for.
    ///
    /// Targeting `id` restores the intent: a repeat of the same account updates it, and a collision
    /// on any OTHER uniqueness constraint is an error the caller has to deal with.
    public func upsertAccount(_ account: Account) async throws {
        try await dbWriter.write { db in _ = try account.upsertAndFetch(db, onConflict: ["id"]) }
    }

    /// Fill in the address once a sync has learned it.
    ///
    /// Separate from `upsertAccount` because it is the ONLY field a sync may write: the id is opaque
    /// and stable, `addedAt` and `sortIndex` belong to the user, and a full upsert from the sync path
    /// would quietly reset both. Gmail push identifies an account by `emailAddress`, so this column is
    /// what a relay message resolves through.
    public func setAccountEmail(id: String, email: String, displayName: String? = nil) async throws {
        try await dbWriter.write { db in
            try db.execute(sql: "UPDATE account SET email = ?, displayName = COALESCE(?, displayName) WHERE id = ?",
                           arguments: [email, displayName, id])
        }
    }

    /// Remove an account and everything belonging to it.
    ///
    /// **The cascade does the work, and that is the design rather than an accident.** `label`, `thread`
    /// and `sync_state` reference `account` with `ON DELETE CASCADE`, and `message`, `message_body`,
    /// `attachment`, `draft`, `pending_mutation`, `inline_image` and `message_label` follow through
    /// their own composite foreign keys. A-001 is what makes that safe to do: the local store is a
    /// cache of Gmail's state, so nothing is lost here that Gmail does not still hold. The cost is a
    /// full resync if the account is added back, which the confirmation states rather than hides.
    ///
    /// `deleteOne(db, key:)` is safe HERE and nowhere near a mail table: `account.id` is a
    /// single-column primary key, while `thread`, `message` and `label` are composite and would TRAP
    /// at runtime rather than fail to compile.
    ///
    /// Removing an id that is not present is deliberately not an error. Remove is reached from a
    /// confirmation dialog that can outlive its row, and failing there would say something alarming
    /// about a state the user already asked for.
    ///
    /// **`send_outbox` is the one table the cascade does NOT reach, and it is deleted here explicitly.**
    /// The table predates `account`: it was created at line ~417 of this file, before the
    /// `createAccount` migration existed, and its `accountId` column arrived later via a plain
    /// `ALTER TABLE ADD COLUMN` (which cannot carry a `REFERENCES` clause against a non-null default).
    /// So `send_outbox` has no foreign key to `account` and no migration since has rebuilt it to add
    /// one. Leaving a removed account's queued sends behind is worse than it looks: every flush path
    /// fans out over `store.accounts()`, so those rows would never be flushed by anything again, and
    /// once a caller scopes `outboxCount` by account they stop being counted too, dead AND invisible.
    /// Do not delete this line as redundant with the cascade above; it is the only thing removing
    /// these rows at all.
    ///
    /// Every queued row of the account leaves the queue's ledger after the commit, found by the
    /// account the ledger recorded for it (`QueueLedgerRow`), not by rows read from the database,
    /// so a row a program hid before the removal and puts back after is refused.
    ///
    /// The revocation is STORED first (`QueueSigner.revokeDurably`, third review 2026-12-21): if it
    /// cannot be, or another copy wrote the ledger, this throws and nothing is removed.
    public func removeAccount(id: String) async throws {
        try queueSigner.revokeDurably([], scope: (accountId: id, messageIds: nil))
        try await dbWriter.write { db in
            try db.execute(sql: "DELETE FROM send_outbox WHERE accountId = ?", arguments: [id])
            _ = try Account.deleteOne(db, key: id)
        }
        queueSigner.revoke(accountId: id)
        queueSigner.persistSoon()
    }

    /// Why `resetLocalCopy` refused: this many changes made on this Mac have not reached Gmail yet
    /// (label changes, trash, sends). A reset deletes the queue with the cache, so they would be lost.
    public struct LocalCopyHasUnsentChanges: Error, Equatable {
        public let count: Int
        /// Of `count`, the sends that FAILED. They are not waiting to go: past their retries they wait
        /// for the user in the Outbox, so the refusal must say to deal with them there (review,
        /// 2026-09-30), not that they will reach Gmail on their own.
        public let failedSends: Int
        public init(count: Int, failedSends: Int = 0) { self.count = count; self.failedSends = failedSends }
    }

    /// Throw away one account's local copy of its mail, KEEPING the account (its sign-in, nickname,
    /// Categorized Inbox and order) so the next sync downloads it all again (founder, 2026-09-29: a
    /// tester whose store goes wrong needs a way out short of deleting folders by hand).
    ///
    /// Deleting `sync_state` is what brings the mail back: an account with no cursor is exactly what
    /// `accountsMissingSyncState` reports, and the next delta runs Phase 1 for it, then the backfill,
    /// the same path a newly added account takes. A-001 is what makes it safe: nothing here is state
    /// Gmail does not hold, EXCEPT the queue of changes not yet sent (`pending_mutation`,
    /// `send_outbox`), which is why a non-empty queue refuses the reset rather than dropping it.
    ///
    /// Children first and explicitly, rather than leaning on the cascade from `thread`: the order is
    /// then a fact of this function, not of a migration's foreign keys. The FTS index follows the
    /// `message` deletes through its triggers, as it does for `removeAccount`. Trusted senders are not
    /// per account and stay.
    ///
    /// The caller must keep sync away while this runs (`MailboxCoordinator.resetLocalCopy`): a delta
    /// that finished after it would write its cursor back with no mail behind it, and the account
    /// would never be offered Phase 1 again.
    public func resetLocalCopy(accountId: String) async throws {
        try await dbWriter.write { db in
            let queued = try Int.fetchOne(db, sql: """
                SELECT (SELECT COUNT(*) FROM pending_mutation WHERE accountId = ?)
                     + (SELECT COUNT(*) FROM send_outbox WHERE accountId = ?)
                """, arguments: [accountId, accountId]) ?? 0
            guard queued == 0 else {
                // A send that waits for the user's OK (`QueueSigner`) does not go on its own either.
                let signer = self.queueSigner
                let failed = try OutboxEntry.filter(Column("accountId") == accountId).fetchAll(db)
                    .count { $0.status == "failed" || !signer.accepts($0) }
                throw LocalCopyHasUnsentChanges(count: queued, failedSends: failed)
            }
            for table in ["message_label", "inline_image", "attachment", "message_body", "draft",
                          "message", "thread", "label", "sync_state"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE accountId = ?", arguments: [accountId])
            }
        }
    }

    /// Rewrite the sidebar order to exactly this sequence.
    ///
    /// `sortIndex` has existed since the `createAccount` migration and `accounts()` has always ordered
    /// by it, but nothing has ever written it: `AccountManager.adopt` sets it once at `max + 1` and it
    /// is never touched again. This is the write path.
    ///
    /// Ids the store does not know are skipped rather than rejected, because the list comes from a
    /// drag in a view that may have been built before an account was removed underneath it.
    public func setAccountOrder(_ ids: [String]) async throws {
        try await dbWriter.write { db in
            var index = 0
            for id in ids {
                try db.execute(sql: "UPDATE account SET sortIndex = ? WHERE id = ?", arguments: [index, id])
                // Only advance for a row that actually moved, so an id the store does not know
                // cannot leave a gap that reorders everything after it.
                if db.changesCount == 1 { index += 1 }
            }
        }
    }

    /// The accounts with no sync cursor yet, meaning Phase 1 has never completed for them, in sidebar
    /// order. (Whether the BACKFILL has finished is `accountsNeedingBackfill`'s question.)
    ///
    /// **This is the question `SessionModel` should have been asking all along.** It asked
    /// `syncState()` about one hardcoded account, which made "have I synced?" a fact about
    /// `Account.migratedID` rather than about the store. One set answers three questions: a newly
    /// added account is missing a cursor, a deleted account is simply not in it, and a fresh install
    /// has every account in it.
    /// Rows that are not an account yet (review 4-accounts-signin #3): no address and never synced.
    /// On a fresh Mac that is the migration's `primary`, there before anyone signs in. Every sign-in
    /// writes its address (`AccountManager.adopt`), and an older row whose address was never resolved
    /// has synced, so neither is one of these.
    public func placeholderAccountIDs() async throws -> Set<String> {
        let unsynced = Set(try await accountsMissingSyncState())
        return Set(try await accounts().filter { $0.email == nil && unsynced.contains($0.id) }.map(\.id))
    }

    public func accountsMissingSyncState() async throws -> [String] {
        try await dbWriter.read { db in
            try String.fetchAll(db, sql: """
                SELECT a.id FROM account a
                LEFT JOIN sync_state s ON s.accountId = a.id
                WHERE s.accountId IS NULL
                ORDER BY a.sortIndex, a.addedAt, a.id
                """)
        }
    }

    /// Writes the Account Added sheet's choices, or the same controls edited later from Settings
    /// (GRE-384), in one transaction.
    ///
    /// Fetch, change, update rather than an `UPDATE` with bound columns, so the stored text goes
    /// through `Account.splitCategories`'s canonical setter and the nickname through
    /// `normalizedNickname`, the one place each rule lives. `fetchOne(db, key:)` is safe: `account.id`
    /// is a single-column key. `setupCompletedAt` is set only while still nil, so an edit keeps the
    /// first confirmation time. An id the store does not know is a no-op: the sheet can outlive a
    /// removed account.
    public func saveAccountSetup(id: String, nickname: String?, categorizedInbox: Bool,
                                 splitCategories: Set<MailCategory>, completedAt: Date) async throws {
        try await dbWriter.write { db in
            guard var account = try Account.fetchOne(db, key: id) else { return }
            account.nickname = Account.normalizedNickname(nickname, address: account.email)
            account.categorizedInbox = categorizedInbox
            account.splitCategories = splitCategories
            if account.setupCompletedAt == nil { account.setupCompletedAt = completedAt }
            try account.update(db)
        }
    }

    /// GRE-383. Each writes one account's row and nothing else.
    public func setEnabledServices(id: String, _ services: Set<GoogleService>) async throws {
        try await dbWriter.write { db in
            guard var account = try Account.fetchOne(db, key: id) else { return }
            account.services = services
            try account.update(db)
            if !services.contains(.contacts) { try Self.deleteContacts(db, accountId: id) }
        }
    }

    /// Switches one service on or off in a single transaction, so a concurrent change to the other
    /// service cannot be overwritten by a stale read.
    public func setService(id: String, _ service: GoogleService, enabled: Bool) async throws {
        try await dbWriter.write { db in
            guard var account = try Account.fetchOne(db, key: id) else { return }
            var services = account.services
            if enabled { services.insert(service) } else { services.remove(service) }
            account.services = services
            try account.update(db)
            if !enabled && service == .contacts { try Self.deleteContacts(db, accountId: id) }
        }
    }

    /// A sign-in's choice of services, as the whole set (GRE-383): the screen showed every switch, so
    /// a service left off goes off rather than staying on from before. One transaction.
    public func setServicesChosen(id: String, _ services: Set<GoogleService>, at date: Date) async throws {
        try await dbWriter.write { db in
            guard var account = try Account.fetchOne(db, key: id) else { return }
            account.services = services
            try account.update(db)
            if !services.contains(.contacts) { try Self.deleteContacts(db, accountId: id) }
        }
    }

    /// Records a token reply's grant. Returns whether it dropped the account's contacts (the new grant
    /// no longer covers Contacts), so the caller can reload the photos drawn from them.
    @discardableResult
    public func setGrantedScopes(id: String, _ scopes: [String]) async throws -> Bool {
        try await dbWriter.write { db in
            // Every refresh reports the grant, and it is nearly always the one already stored: no write.
            let joined = scopes.joined(separator: " ")
            guard var account = try Account.fetchOne(db, key: id), account.grantedScopes != joined else { return false }
            let hadContacts = AccountServices.isGranted(.contacts, granted: account.grantedScopeSet)
            account.grantedScopes = joined
            try account.update(db)
            // A grant that no longer covers Contacts takes the cached contacts with it (GRE-381).
            if hadContacts && !AccountServices.isGranted(.contacts, granted: account.grantedScopeSet) {
                try Self.deleteContacts(db, accountId: id)
                return true
            }
            return false
        }
    }

    /// Accounts whose Account Added sheet is still owed, in sidebar order (GRE-384).
    ///
    /// Only accounts with a resolved address: the sheet shows it, and every real sign-in resolves it
    /// (`AccountManager.adopt`) before the mailbox opens. It also keeps a bare test store, whose
    /// `primary` row has no address, from presenting a sheet in every test that starts a coordinator.
    public func accountsAwaitingSetup() async throws -> [Account] {
        try await dbWriter.read { db in
            try Account.filter(Column("setupCompletedAt") == nil && Column("email") != nil)
                .order(Column("sortIndex"), Column("addedAt"), Column("id"))
                .fetchAll(db)
        }
    }
}

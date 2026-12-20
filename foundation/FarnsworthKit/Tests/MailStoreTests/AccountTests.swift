import XCTest
import GRDB
@testable import MailStore

/// Step one of multiple accounts (GRE-205): every row has an owner, and nothing else changes.
///
/// The value of this slice is entirely in what it does NOT do. Queries stay account-blind, which is
/// correct while there is one account, so the migration can be proved safe on a real store before a
/// single code path starts filtering on the new column.
final class AccountTests: XCTestCase {
    func testAFreshStoreHasExactlyOneAccountAndItHasNoEmailYet() async throws {
        let s = try MailStore()
        let accounts = try await s.accounts()
        XCTAssertEqual(accounts.map(\.id), [Account.migratedID])
        // The migration has no network, so it cannot know the address. Guessing one would be worse
        // than admitting it is unknown.
        XCTAssertNil(accounts.first?.email)
    }

    /// The one field a sync may write, and the reason it is not a full upsert.
    func testResolvingTheEmailLeavesEverythingElseAlone() async throws {
        let s = try MailStore()
        let fetchedBefore = try await s.account(id: Account.migratedID)
        let before = try XCTUnwrap(fetchedBefore)
        try await s.upsertAccount(Account(id: Account.migratedID, email: nil, displayName: nil,
                                          addedAt: before.addedAt, sortIndex: 7))

        try await s.setAccountEmail(id: Account.migratedID, email: "lee@x.com", displayName: "Lee")

        let fetchedAfter = try await s.account(id: Account.migratedID)
        let after = try XCTUnwrap(fetchedAfter)
        XCTAssertEqual(after.email, "lee@x.com")
        XCTAssertEqual(after.displayName, "Lee")
        XCTAssertEqual(after.sortIndex, 7, "a sync reset a field the user owns")
        XCTAssertEqual(after.addedAt.timeIntervalSince1970, before.addedAt.timeIntervalSince1970, accuracy: 1)
    }

    /// Every existing caller and fixture constructs mail without naming an account, so the MODEL's
    /// default is what assigns one. (The COLUMN's default covers a different case — rows already on
    /// disk — and is tested by `AccountMigrationTests`. The two are easy to conflate: a mutation that
    /// removed the column default left this test green, because the structs write the value
    /// explicitly.)
    func testMailWrittenByCodeThatKnowsNothingAboutAccountsLandsOnTheMigratedOne() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", subject: "S")])

        let owners = try await s.dbWriter.read { db -> [String] in
            try String.fetchAll(db, sql: """
                SELECT accountId FROM message
                UNION SELECT accountId FROM thread
                UNION SELECT accountId FROM label
                """)
        }
        XCTAssertEqual(owners, [Account.migratedID])
    }

    /// A second account's rows coexist without disturbing the first's, which is the whole point of
    /// the column. Read through raw SQL on purpose: no query filters by account yet, and a test that
    /// went through one would be testing something that does not exist.
    func testASecondAccountsMailIsDistinguishableInTheStore() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "acct-2", email: "work@y.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "t1"),
                                   Thread(id: "t2", accountId: "acct-2")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", subject: "mine"),
                                    Message(id: "m2", threadId: "t2", subject: "work",
                                            accountId: "acct-2")])

        let work = try await s.dbWriter.read { db in
            try String.fetchAll(db, sql: "SELECT subject FROM message WHERE accountId = ? ORDER BY id",
                                arguments: ["acct-2"])
        }
        XCTAssertEqual(work, ["work"])

        // And the account-blind queries still see everything, which is what "changes no behaviour"
        // means and is exactly what a unified view will want.
        let all = try await s.dbWriter.read { db in try Message.fetchCount(db) }
        XCTAssertEqual(all, 2)
    }

    /// Two accounts, each with its own INBOX, each keeping its own name and colour.
    ///
    /// This test used to assert the OPPOSITE, as a statement of the limitation left by step one: with
    /// `id` alone as the key, the second account's INBOX overwrote the first's. Step two made the key
    /// the pair, so the assertion inverted rather than the test being deleted.
    func testEachAccountHasItsOwnInbox() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "acct-2"))
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system", bgColor: "#111111")])
        try await s.upsertLabels([Label(id: "INBOX", name: "Bandeja", type: "system",
                                        bgColor: "#222222", accountId: "acct-2")])

        let described = try await s.dbWriter.read { db -> [String] in
            try String.fetchAll(db, sql: """
                SELECT accountId || ' ' || name || ' ' || bgColor
                FROM label WHERE id = 'INBOX' ORDER BY accountId
                """)
        }
        XCTAssertEqual(described, ["acct-2 Bandeja #222222", "primary Inbox #111111"],
                       "one account's INBOX overwrote the other's name and colour")
    }

    /// Deleting a label takes its associations with it, and ONLY that account's. That cascade is what
    /// GRE-485 recorded as load-bearing, and making the key composite is exactly the kind of change
    /// that quietly drops a foreign key.
    ///
    /// `m2`'s `MessageLabel` names `accountId: "acct-2"` explicitly (GRE-205 Task 2): `upsertMessageLabels`
    /// no longer derives the account from the message, so a row whose stated account does not match the
    /// message's own is silently skipped (see `testALabelAssociationTakesItsAccountFromTheRow` below).
    /// This fixture has to say which account each association belongs to, same as production does.
    func testDeletingALabelStillCascadesAndStopsAtTheAccountBoundary() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "acct-2"))
        try await s.upsertLabels([Label(id: "L1", name: "Mercury", type: "user"),
                                  Label(id: "L1", name: "Mercury", type: "user", accountId: "acct-2")])
        try await s.upsertThreads([Thread(id: "t1"), Thread(id: "t2", accountId: "acct-2")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1"),
                                    Message(id: "m2", threadId: "t2", accountId: "acct-2")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "L1"),
                                         MessageLabel(messageId: "m2", labelId: "L1", accountId: "acct-2")])

        try await s.deleteLabel(id: "L1", accountId: Account.migratedID)   // the migrated account's

        let left = try await s.dbWriter.read { db -> [String] in
            try String.fetchAll(db, sql: "SELECT messageId || ' ' || accountId FROM message_label ORDER BY messageId")
        }
        XCTAssertEqual(left, ["m2 acct-2"],
                       "the cascade did not fire, or it crossed the account boundary")
    }

    /// The account is taken from the ROW, not guessed from the message (GRE-205 Task 2, superseding
    /// this test's earlier claim that it came from the message and never the caller). `upsertMessageLabels`
    /// used to derive the account by looking the message up, so a `MessageLabel` built with no account
    /// (or the wrong one) still landed correctly; now the caller must name the message's own account, or
    /// the write is skipped rather than filed under the wrong one. That skip is what keeps the safety
    /// property this test is named for: a caller that gets the account wrong cannot mis-file a label
    /// association, it just fails to write one.
    func testALabelAssociationTakesItsAccountFromTheRow() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "acct-2"))
        try await s.upsertLabels([Label(id: "L1", name: "Work", type: "user", accountId: "acct-2")])
        try await s.upsertThreads([Thread(id: "t2", accountId: "acct-2")])
        try await s.upsertMessages([Message(id: "m2", threadId: "t2", accountId: "acct-2")])

        // Naming no account defaults to the migrated one, which is not where `m2` lives: nothing is
        // written, rather than a label landing under the wrong account.
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "L1")])
        let afterWrongAccount = try await s.dbWriter.read { db in
            try String.fetchOne(db, sql: "SELECT accountId FROM message_label WHERE messageId = 'm2'")
        }
        XCTAssertNil(afterWrongAccount, "m2 belongs to acct-2; a row naming the migrated account must write nothing")

        // Naming the message's own account writes it there.
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "L1", accountId: "acct-2")])
        let owner = try await s.dbWriter.read { db in
            try String.fetchOne(db, sql: "SELECT accountId FROM message_label WHERE messageId = 'm2'")
        }
        XCTAssertEqual(owner, "acct-2")
    }
}

/// Does the account migration survive a database that already holds mail?
///
/// This is the test the slice exists for. Every other one here runs against a store built by the
/// whole migrator at once, which is the case that cannot fail: the columns and the data arrive
/// together. The founder's live store is the opposite — hundreds of messages written before the
/// column existed — and nothing else in this suite would notice if the migration lost them.
///
/// `DatabaseMigrator.migrate(_:upTo:)` is what makes it reachable: build the schema as it stood
/// BEFORE this work, write mail into it, then run the rest.
final class AccountMigrationTests: XCTestCase {
    /// The last migration before `createAccount`. Named rather than computed, so that adding another
    /// migration later does not silently move the "before" point and stop testing the upgrade.
    private static let previousSchema = "addOutboxSendAfter"

    private func storeWithPreExistingMail() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try MailStore.migrator.migrate(queue, upTo: Self.previousSchema)
        try queue.write { db in
            XCTAssertFalse(try db.columns(in: "message").contains { $0.name == "accountId" },
                           "the old schema already has the column, so this proves nothing")
            try db.execute(sql: "INSERT INTO label (id, name, type) VALUES ('INBOX', 'Inbox', 'system')")
            try db.execute(sql: "INSERT INTO thread (id) VALUES ('t1')")
            try db.execute(sql: """
                INSERT INTO message (id, threadId, subject, hasAttachments) VALUES ('m1', 't1', 'older mail', 0)
                """)
            try db.execute(sql: "INSERT INTO message_label (messageId, labelId) VALUES ('m1', 'INBOX')")
            // One row in every table the composite-key rebuild has to carry across. A migration that
            // drops one of these loses a body, a file or a queued triage action with nothing failing.
            try db.execute(sql: "INSERT INTO message_body (messageId, html, cachedAt) VALUES ('m1', '<p>hi</p>', '2026-01-01')")
            try db.execute(sql: "INSERT INTO attachment (id, messageId, filename) VALUES ('a1', 'm1', 'f.pdf')")
            try db.execute(sql: "INSERT INTO inline_image (messageId, contentId, mimeType, filePath) VALUES ('m1', 'cid1', 'image/png', '/tmp/x.png')")
            try db.execute(sql: """
                INSERT INTO pending_mutation (id, messageId, addLabels, removeLabels, createdAt)
                VALUES ('p1', 'm1', 'STARRED', '', '2026-01-01')
                """)
            try db.execute(sql: "INSERT INTO draft (id, messageId, threadId) VALUES ('d1', 'm1', 't1')")
            // The one this migration nearly dropped: a draft with NO message. An inner join on the
            // message would have taken it silently, and 20 of the founder's 22 look like this.
            try db.execute(sql: "INSERT INTO draft (id, messageId, threadId) VALUES ('d2', NULL, 't1')")
        }
        return queue
    }

    func testMailWrittenBeforeTheColumnExistedSurvivesAndGetsAnOwner() throws {
        let queue = try storeWithPreExistingMail()

        try MailStore.migrator.migrate(queue)   // the upgrade under test

        try queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT subject FROM message WHERE id = 'm1'"),
                           "older mail", "the upgrade lost mail that was already on disk")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT accountId FROM message WHERE id = 'm1'"),
                           Account.migratedID)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT accountId FROM thread WHERE id = 't1'"),
                           Account.migratedID)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT accountId FROM label WHERE id = 'INBOX'"),
                           Account.migratedID)
            // The join survives the table REBUILD that step two does, and gains the account it
            // inherits from its message. Losing these would mean every message on the founder's
            // store forgetting which mailboxes it is in, with no error anywhere.
            let link = try String.fetchOne(db, sql: "SELECT messageId || ' ' || labelId || ' ' || accountId FROM message_label")
            XCTAssertEqual(link, "m1 INBOX \(Account.migratedID)")
        }
    }

    /// The rebuild copies every column, not only the keys. A label's colour and visibility are the
    /// parts a careless INSERT ... SELECT drops silently, because nothing reads them until the
    /// sidebar is next drawn.
    func testTheRebuildKeepsWhatIsInTheLabelRowsAndNotJustTheirIds() throws {
        let queue = try DatabaseQueue()
        try MailStore.migrator.migrate(queue, upTo: Self.previousSchema)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO label (id, name, type, textColor, bgColor, messageListVisibility, labelListVisibility) VALUES ('Label_7', 'Mercury', 'user', '#ffffff', '#8e63ce', 'show', 'labelShow')")
        }

        try MailStore.migrator.migrate(queue)

        try queue.read { db in
            let described = try String.fetchOne(db, sql: "SELECT name || ' ' || type || ' ' || textColor || ' ' || bgColor || ' ' || messageListVisibility || ' ' || labelListVisibility || ' ' || accountId FROM label WHERE id = 'Label_7'")
            XCTAssertEqual(described, "Mercury user #ffffff #8e63ce show labelShow \(Account.migratedID)")
        }
    }

    /// Foreign keys survive a rebuild only if they are rewritten onto the new tables, and SQLite will
    /// not tell you if they were not: the constraint simply stops existing.
    func testTheRebuiltTablesStillCarryTheirForeignKeys() throws {
        let queue = try DatabaseQueue()
        try MailStore.migrator.migrate(queue)
        try queue.read { db in
            let onMessageLabel = try db.foreignKeys(on: "message_label")
            XCTAssertTrue(onMessageLabel.contains { $0.destinationTable == "label" },
                          "the cascade from a deleted label is gone")
            XCTAssertTrue(onMessageLabel.contains { $0.destinationTable == "message" })
            let onLabel = try db.foreignKeys(on: "label")
            XCTAssertTrue(onLabel.contains { $0.destinationTable == "account" },
                          "a label can now outlive the account it belongs to")
        }
    }

    /// The account row has to exist, or every message points at an owner that does not.
    func testTheUpgradeCreatesTheAccountThoseRowsNowClaim() throws {
        let queue = try storeWithPreExistingMail()
        try MailStore.migrator.migrate(queue)

        try queue.read { db in
            let ids = try String.fetchAll(db, sql: "SELECT id FROM account")
            XCTAssertEqual(ids, [Account.migratedID])
        }
    }

    /// Running it twice must be a no-op. The app migrates on every launch.
    func testTheUpgradeIsIdempotent() throws {
        let queue = try storeWithPreExistingMail()
        try MailStore.migrator.migrate(queue)
        try MailStore.migrator.migrate(queue)

        try queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM account"), 1)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message"), 1)
        }
    }

    // MARK: A message's identity is (account, id)

    /// The whole point. Two accounts each holding a message with the SAME Gmail id, both intact.
    /// Before the composite key, the second `upsertMessages` silently overwrote the first account's
    /// row — body, labels and thread with it — and nothing could detect it afterwards.
    func testTwoAccountsCanHoldTheSameGmailID() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        for account in [Account.migratedID, "second"] {
            try await store.upsertThreads([Thread(id: "t1", accountId: account)])
            try await store.upsertMessages([Message(id: "shared", threadId: "t1",
                                                    subject: "from \(account)", accountId: account)])
        }
        // Read per account (GRE-205 Task 8: the bare, unqualified `messages(inThread:)` this used to
        // read through is gone) rather than through a union: each account's copy must exist on its
        // own, which is the more precise version of the same claim.
        let migratedRows = try await store.messages(inThread: "t1", accountId: Account.migratedID)
        let secondRows = try await store.messages(inThread: "t1", accountId: "second")
        XCTAssertEqual(migratedRows.map(\.subject), ["from \(Account.migratedID)"], "one account's message overwrote the other's")
        XCTAssertEqual(secondRows.map(\.subject), ["from second"], "one account's message overwrote the other's")
    }

    /// The dependent tables have to be keyed by the pair too, or the collision just moves down a
    /// level: one body, one set of labels, shared between two different messages.
    func testTwoAccountsKeepSeparateBodiesAndLabelsForOneGmailID() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        for account in [Account.migratedID, "second"] {
            try await store.upsertThreads([Thread(id: "t1", accountId: account)])
            try await store.upsertMessages([Message(id: "shared", threadId: "t1", accountId: account)])
            try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system", accountId: account)])
            try await store.setBody(MessageBody(messageId: "shared", html: "body of \(account)",
                                                accountId: account), messageID: "shared")
        }
        let bodies = try await store.dbWriter.read { db in
            try String.fetchAll(db, sql: "SELECT html FROM message_body ORDER BY accountId")
        }
        XCTAssertEqual(Set(bodies), ["body of \(Account.migratedID)", "body of second"],
                       "one account's body overwrote the other's")
        // The name says labels too. Before GRE-205 Task 8 this could only guess which of the two
        // colliding accounts a bare label write landed on (the `ORDER BY accountId LIMIT 1` residual
        // `MailStore.link` used to document); naming the account explicitly here is what that scoping
        // step buys: the write and the queue entry land on EXACTLY the account named, not merely "one
        // of the two, deterministically".
        _ = try await store.applyLabelChange(messageID: "shared", accountId: Account.migratedID, add: ["INBOX"], remove: [])
        let links = try await store.dbWriter.read { db in
            try String.fetchAll(db, sql: "SELECT accountId FROM message_label WHERE labelId = 'INBOX'")
        }
        XCTAssertEqual(links, [Account.migratedID], "a scoped label write against a colliding id must land on the account named, not the other")
        let queued = try await store.pendingMutations(accountId: Account.migratedID)
        XCTAssertEqual(queued.count, 1, "and must queue exactly one mutation, under the account named")
    }

    /// Every dependent row the rebuild has to carry, checked by value rather than by count — a copy
    /// that drops a column reads as success to a count.
    func testTheRebuildCarriesEveryDependentRowAcross() throws {
        let queue = try storeWithPreExistingMail()
        try MailStore.migrator.migrate(queue)
        try queue.read { db in
            let owner = Account.migratedID
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT html || ' ' || accountId FROM message_body"),
                           "<p>hi</p> \(owner)")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT filename || ' ' || accountId FROM attachment"),
                           "f.pdf \(owner)")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT contentId || ' ' || accountId FROM inline_image"),
                           "cid1 \(owner)")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT addLabels || ' ' || accountId FROM pending_mutation"),
                           "STARRED \(owner)")
            // Both drafts, including the one with no message. The inner join that works for every
            // other table would have dropped it.
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM draft"), 2)
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT accountId FROM draft WHERE id = 'd2'"), owner)
        }
    }

    /// `message_ft` is an EXTERNAL-CONTENT FTS5 table: it stores no text and resolves every hit
    /// through `message`'s ROWID, via triggers that live on `message` and die with it. A rebuild that
    /// does not deal with that leaves search confidently answering from a map of rowids that no
    /// longer means anything — correct-looking results for the wrong messages, and nothing failing.
    func testSearchStillFindsMailAfterTheRebuild() throws {
        let queue = try storeWithPreExistingMail()
        try MailStore.migrator.migrate(queue)
        try queue.read { db in
            let found = try String.fetchAll(db, sql: """
                SELECT m.id FROM message m JOIN message_ft f ON f.rowid = m.rowid
                WHERE message_ft MATCH 'older'
                """)
            XCTAssertEqual(found, ["m1"], "the full-text index no longer points at the right message")
        }
        // FTS5's OWN check, and the strongest available: `integrity-check` walks the index and
        // compares it against the external content table, throwing SQLITE_CORRUPT on any
        // disagreement. Searching for a known word proves one row resolves; this proves the whole
        // index does, including rows no query in this test ever touches.
        try queue.write { db in
            try db.execute(sql: "INSERT INTO message_ft(message_ft) VALUES('integrity-check')")
        }
        // And the triggers are back, so mail arriving AFTER the migration is indexed too.
        try queue.write { db in
            try db.execute(sql: "INSERT INTO message (id, accountId, threadId, subject) VALUES ('m2', ?, 't1', 'newer mail')",
                           arguments: [Account.migratedID])
        }
        try queue.read { db in
            let found = try String.fetchAll(db, sql: """
                SELECT m.id FROM message m JOIN message_ft f ON f.rowid = m.rowid
                WHERE message_ft MATCH 'newer'
                """)
            XCTAssertEqual(found, ["m2"], "the synchronizing triggers were not recreated on the new table")
        }
    }

    /// A composite primary key removes the single-column index everything relied on, and the queries
    /// stay CORRECT while becoming full scans — 143s against a 5s budget when this was missed.
    func testTheLeadingColumnIndexesSurviveTheCompositeKey() throws {
        let queue = try DatabaseQueue()
        try MailStore.migrator.migrate(queue)
        try queue.read { db in
            // The `detail` column, matching `IndexPlanTests`: a plain `String.fetchAll` takes the
            // first column, which is an integer node id, so the assertion could never see an index.
            // Every leading column the composite keys took away. `message_label.labelId` is
            // deliberately absent: an index there measured 3x SLOWER on 20,000 messages, for the
            // reason recorded beside the migration's index block.
            for (table, index, column) in [("message", "message_on_id", "id"),
                                           ("thread", "thread_on_id", "id"),
                                           ("message_body", "message_body_on_messageId", "messageId"),
                                           ("message_label", "message_label_on_messageId", "messageId"),
                                           ("draft", "draft_on_id", "id"),
                                           ("inline_image", "inline_image_on_messageId", "messageId"),
                                           ("attachment", "attachment_on_messageId", "messageId")] {
                let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT * FROM \(table) WHERE \(column) = 'x'")
                    .map { ($0["detail"] as String?) ?? "" }
                    .joined(separator: " | ")
                XCTAssertTrue(plan.contains(index),
                              "a lookup on \(table).\(column) must not scan: \(plan)")
            }
        }
    }

    // MARK: A sync cursor belongs to an account

    /// The one that would cost the founder a full mailbox enumeration if it were wrong. `historyId`
    /// is Gmail's cursor into the change log; losing it is not data loss, but the next launch would
    /// enumerate every message instead of asking for changes.
    func testTheMigrationKeepsTheExistingSyncCursor() throws {
        let queue = try DatabaseQueue()
        try MailStore.migrator.migrate(queue, upTo: "messagesAreScopedToAnAccount")
        try queue.write { db in
            // INSERT, not UPDATE: the table is EMPTY until something syncs. The first version of
            // this used an UPDATE, which matched nothing and made the test assert against a cursor
            // that was never seeded — the guard below is what caught it.
            try db.execute(sql: "INSERT INTO sync_state (id, historyId) VALUES (1, '999')")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT historyId FROM sync_state"), "999",
                           "the fixture did not actually seed a cursor")
        }

        try MailStore.migrator.migrate(queue)   // the upgrade under test

        try queue.read { db in
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT historyId FROM sync_state"), "999",
                           "the upgrade threw away the cursor, forcing a full resync")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT accountId FROM sync_state"),
                           Account.migratedID)
        }
    }

    /// Two accounts, two cursors. One row for both is not a limitation to work around — Gmail's
    /// `history.list` answers a foreign cursor with a 404, which this codebase reads as "resync
    /// everything", so a shared row makes each account's delta destroy the other's position.
    func testEachAccountKeepsItsOwnCursor() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        try await store.setSyncState(SyncState(historyId: "100"))
        try await store.setSyncState(SyncState(historyId: "200", accountId: "second"))

        let first = try await store.syncState()
        let second = try await store.syncState(accountId: "second")
        XCTAssertEqual(first?.historyId, "100")
        XCTAssertEqual(second?.historyId, "200", "one account's cursor overwrote the other's")
    }

    /// No row until an account has synced once, which is exactly what `fullSync` tests for.
    func testAnAccountThatHasNeverSyncedHasNoCursor() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        let none = try await store.syncState(accountId: "second")
        XCTAssertNil(none)
    }

    // MARK: Triage on a SECOND account
    //
    // Every one of these was invisible to this suite by construction until now: each fixture had one
    // account, and each defect was a write silently scoped to `Account.migratedID`. They use distinct
    // message ids, so nothing here depends on the collision case — these are the ordinary paths.

    /// Two accounts, one thread each, distinct ids.
    private func twoAccountStore() async throws -> MailStore {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        for (account, mid) in [(Account.migratedID, "m-a"), ("second", "m-b")] {
            try await store.upsertThreads([Thread(id: "t-\(account)", accountId: account)])
            try await store.upsertMessages([Message(id: mid, threadId: "t-\(account)", accountId: account)])
            // Both labels per account: `message_label` has a composite foreign key to `label`, so a
            // label this account does not have is a constraint failure rather than a missing row.
            try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system", accountId: account),
                                          Label(id: "STARRED", name: "Starred", type: "system", accountId: account)])
            _ = try await store.applyLabelChange(messageID: mid, accountId: account, add: ["INBOX"], remove: [])
        }
        return store
    }

    /// Removing a label from the SECOND account's mail has to actually remove it. A record-based
    /// `MessageLabel(...).delete(db)` keys on the record's defaulted account, so it matched nothing
    /// here — every archive, trash, put-back and unstar on a second account was a local no-op while
    /// still reaching Gmail.
    func testRemovingALabelFromTheSecondAccountActuallyRemovesIt() async throws {
        let store = try await twoAccountStore()
        _ = try await store.applyLabelChange(messageID: "m-b", accountId: "second", add: [], remove: ["INBOX"])
        let rows = try await store.dbWriter.read { db in
            try String.fetchAll(db, sql: "SELECT accountId FROM message_label WHERE labelId = 'INBOX' ORDER BY accountId")
        }
        XCTAssertEqual(rows, [Account.migratedID],
                       "the second account's label was not removed, or the first account's was")
    }

    /// And the mutation has to be queued against the account that owns the message. Built with the
    /// defaulted account it names a message that account does not have, the composite foreign key
    /// rejects it, and the WHOLE optimistic write rolls back — triage dead on the second account.
    func testTriageOnTheSecondAccountQueuesAgainstThatAccount() async throws {
        let store = try await twoAccountStore()
        _ = try await store.applyLabelChange(messageID: "m-b", accountId: "second", add: ["STARRED"], remove: [])
        let queued = try await store.dbWriter.read { db in
            try String.fetchAll(db, sql: "SELECT accountId || ':' || messageId FROM pending_mutation WHERE addLabels = 'STARRED'")
        }
        XCTAssertEqual(queued, ["second:m-b"], "the mutation was queued against the wrong account")
    }

    /// The authoritative label re-ingest is the most destructive statement in the store. Unqualified
    /// it strips every account's labels for these ids and writes back only the syncing account's —
    /// the GRE-290 "confidently wrong data" shape, one account over. Uses a COLLIDING id, because
    /// that is the only way two accounts share a key here.
    func testTheAuthoritativeLabelReingestOnlyTouchesItsOwnAccount() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        for account in [Account.migratedID, "second"] {
            try await store.upsertThreads([Thread(id: "t1", accountId: account)])
            try await store.upsertMessages([Message(id: "shared", threadId: "t1", accountId: account)])
            try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system", accountId: account)])
        }
        try await store.dbWriter.write { db in
            for account in [Account.migratedID, "second"] {
                try db.execute(sql: "INSERT INTO message_label (messageId, labelId, accountId) VALUES ('shared', 'INBOX', ?)",
                               arguments: [account])
            }
        }
        // The second account re-ingests and Gmail says the label is gone there.
        try await store.replaceMessageLabels(forMessageIDs: ["shared"], with: [], accountId: "second")
        let left = try await store.dbWriter.read { db in
            try String.fetchAll(db, sql: "SELECT accountId FROM message_label WHERE messageId = 'shared'")
        }
        XCTAssertEqual(left, [Account.migratedID],
                       "one account's sync deleted the other account's labels")
    }

    /// The backstop under `AccountManager`'s duplicate guard (GRE-205). That guard is a read and a
    /// write across two awaits with nothing serialising them, so two adoptions racing between them
    /// both pass it; this makes the outcome impossible rather than improbable.
    func testTwoAccountsCannotShareOneMailbox() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "a", email: "lee@greystoneco.example"))
        // The specific error matters. A bare `catch {}` would keep passing if `upsertAccount` began
        // failing for some unrelated reason, which is a green test proving nothing.
        for (id, email) in [("b", "lee@greystoneco.example"),
                            // ASCII case-folded, matching what a user would consider one mailbox.
                            ("c", "Lee@Greystoneco.example")] {
            do {
                try await store.upsertAccount(Account(id: id, email: email))
                XCTFail("a second row was allowed to claim one mailbox (\(email))")
            } catch let error as DatabaseError {
                XCTAssertEqual(error.resultCode, .SQLITE_CONSTRAINT, "wrong failure: \(error)")
            }
        }
        let ids = try await store.accounts().map(\.id)
        XCTAssertEqual(Set(ids), [Account.migratedID, "a"], "a rejected insert must leave no row")
    }

    /// NULLs are distinct to SQLite, and that is load-bearing rather than incidental: an account whose
    /// address is not resolved yet is the normal state after the migration and while a sign-in is
    /// pending, so a unique index that collapsed them would make a second account unaddable.
    func testAnyNumberOfAccountsMayHaveAnUnresolvedAddress() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "a"))
        try await store.upsertAccount(Account(id: "b"))
        let ids = try await store.accounts().map(\.id)
        XCTAssertEqual(Set(ids), [Account.migratedID, "a", "b"])
    }

    /// Migrations are APPENDED, never inserted. GRDB applies unapplied migrations in registration
    /// order, so putting a new one ahead of one the founder's store has already run means it executes
    /// out of order against a schema it was not written for. This caught the mistake twice: the first
    /// cut of this work registered `createAccount` before `addOutboxSendAfter`, and `oneAccountPerMailbox`
    /// tripped the earlier version of this test, which is how it came to be written this way.
    ///
    /// Pinning the historical PREFIX rather than the last two names is deliberate. The old form named
    /// the tail, so every ordinary append failed it and had to edit it — a test you must edit to make
    /// something pass teaches you to edit it without reading it. A prefix ignores appends, which are
    /// always fine, and fails on an insertion or a reorder anywhere in the history, which never are.
    ///
    /// The cost of that choice, stated so it is a known one: a migration APPENDED after the recorded
    /// prefix is unprotected until someone extends the list, and nothing forces them to. Extend it
    /// whenever a migration has reached a real store.
    func testMigrationsAreOnlyEverAppended() throws {
        let shipped = [
            "createLabel", "createThreadAndMessage", "createMessageLabel", "createMessageBody",
            "createAttachmentDraftSyncState", "createMessageFTS", "createPendingMutation",
            "addDraftThreadId", "addMutationOperation", "createSendOutbox", "addOutboxLastAttemptAt",
            "addForeignKeyIndexes", "addMutationLastAttemptAt", "addMessageDateIndex",
            "addInlineImages", "createImageTrustedSender", "addOutboxSendAfter", "createAccount",
            "labelsAreScopedToAnAccount", "oneAccountPerMailbox", "messagesAreScopedToAnAccount",
            "syncStateIsPerAccount", "addBackfillCompletedAt", "addAccountInboxLayout",
        ]
        let actual = Array(MailStore.migrator.migrations.prefix(shipped.count))
        XCTAssertEqual(actual, shipped,
                       "a migration was inserted or reordered ahead of one the founder's store has run")
    }
}

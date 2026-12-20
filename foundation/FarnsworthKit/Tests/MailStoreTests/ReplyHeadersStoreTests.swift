import XCTest
import GRDB
@testable import MailStore

/// Reply headers stored locally (app/reply-headers-design.md).
final class ReplyHeadersStoreTests: XCTestCase {
    private func seeded() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T1")])
        return s
    }

    func testTheHeadersRoundTrip() async throws {
        let s = try await seeded()
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", messageIdHeader: "<m1@x>",
                                            referencesHeader: "<r@x>", replyToHeader: "")])
        let m = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(m?.messageIdHeader, "<m1@x>")
        XCTAssertEqual(m?.referencesHeader, "<r@x>")
        XCTAssertEqual(m?.replyToHeader, "")
    }

    /// The guard: a save that carries no headers (any writer that does not know them) keeps the ones
    /// stored. `upsertMessages` is a full-column upsert, so without the guard this blanks them.
    func testASaveWithoutHeadersKeepsTheStoredOnes() async throws {
        let s = try await seeded()
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", messageIdHeader: "<m1@x>",
                                            referencesHeader: "<r@x>", replyToHeader: "a@x")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", subject: "changed")])
        let m = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(m?.subject, "changed")
        XCTAssertEqual(m?.messageIdHeader, "<m1@x>")
        XCTAssertEqual(m?.referencesHeader, "<r@x>")
        XCTAssertEqual(m?.replyToHeader, "a@x")
    }

    /// Review finding 3: the guard keeps headers per ACCOUNT. Another account's message with the same
    /// id, saved without headers, must not take this one's.
    func testTheGuardDoesNotLendOneAccountsHeadersToAnother() async throws {
        let s = try await seeded()
        try await s.upsertAccount(Account(id: "second", email: "b@x", sortIndex: 1))
        try await s.upsertThreads([Thread(id: "T1", accountId: "second")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", messageIdHeader: "<a@x>",
                                            referencesHeader: "", replyToHeader: "")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", accountId: "second")])
        let b = try await s.message(id: "M1", accountId: "second")
        let a = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertNil(b?.messageIdHeader, "the second account's message took the first account's headers")
        XCTAssertEqual(a?.messageIdHeader, "<a@x>")
    }

    /// A save that DOES carry headers replaces them (a re-sync is the newer truth).
    func testASaveWithHeadersReplacesThem() async throws {
        let s = try await seeded()
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", messageIdHeader: "<old@x>",
                                            referencesHeader: "", replyToHeader: "")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", messageIdHeader: "<new@x>",
                                            referencesHeader: "<r@x>", replyToHeader: "")])
        let m = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(m?.messageIdHeader, "<new@x>")
        XCTAssertEqual(m?.referencesHeader, "<r@x>")
    }

    func testCaptureFillsOnlyMessagesWithoutHeadersAndOnlyThatAccount() async throws {
        let s = try await seeded()
        try await s.upsertAccount(Account(id: "second", email: "b@x", sortIndex: 1))
        try await s.upsertThreads([Thread(id: "T1", accountId: "second")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"),
                                    Message(id: "M1", threadId: "T1", accountId: "second"),
                                    Message(id: "M2", threadId: "T1", messageIdHeader: "<kept@x>",
                                            referencesHeader: "", replyToHeader: "")])
        try await s.captureReplyHeaders(messageID: "M1", accountId: Account.migratedID,
                                        messageId: "<m1@x>", references: "", replyTo: "")
        try await s.captureReplyHeaders(messageID: "M2", accountId: Account.migratedID,
                                        messageId: "<other@x>", references: "", replyTo: "")
        let m1 = try await s.message(id: "M1", accountId: Account.migratedID)
        let m1b = try await s.message(id: "M1", accountId: "second")
        let m2 = try await s.message(id: "M2", accountId: Account.migratedID)
        XCTAssertEqual(m1?.messageIdHeader, "<m1@x>")
        XCTAssertNil(m1b?.messageIdHeader, "another account's row with the same id was written")
        XCTAssertEqual(m2?.messageIdHeader, "<kept@x>", "captured headers were overwritten")
    }

    /// The migration on a store that already holds mail: old rows read NULL, nothing else changes.
    func testTheMigrationLeavesExistingMailAloneAndReadsNull() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("rh-\(UUID().uuidString).sqlite").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let queue = try DatabaseQueue(path: path)
        try MailStore.migrator.migrate(queue, upTo: "addAccountInboxLayout")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO thread (id, accountId) VALUES ('T1', ?)", arguments: [Account.migratedID])
            try db.execute(sql: "INSERT INTO message (id, threadId, subject, hasAttachments, accountId) VALUES ('M1', 'T1', 'kept', 0, ?)",
                           arguments: [Account.migratedID])
        }
        try MailStore.migrator.migrate(queue)
        let row = try queue.read { db in
            try Row.fetchOne(db, sql: "SELECT subject, messageIdHeader, referencesHeader, replyToHeader FROM message WHERE id = 'M1'")
        }
        XCTAssertEqual(row?["subject"] as String?, "kept")
        XCTAssertNil(row?["messageIdHeader"] as String?)
        XCTAssertNil(row?["referencesHeader"] as String?)
        XCTAssertNil(row?["replyToHeader"] as String?)
    }
}

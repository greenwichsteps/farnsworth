import XCTest
import GRDB
@testable import MailStore

/// GRE-574: a message keeps its List-Unsubscribe and List-Unsubscribe-Post headers
/// (app/gre-574-unsubscribe-design.md), the reply-headers shape.
final class ListUnsubscribeStoreTests: XCTestCase {
    private func seeded() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T1")])
        return s
    }

    func testTheHeadersRoundTrip() async throws {
        let s = try await seeded()
        try await s.upsertMessages([Message(id: "M1", threadId: "T1",
                                            listUnsubscribeHeader: "<https://x.example/u>",
                                            listUnsubscribePostHeader: "List-Unsubscribe=One-Click")])
        let m = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(m?.listUnsubscribeHeader, "<https://x.example/u>")
        XCTAssertEqual(m?.listUnsubscribePostHeader, "List-Unsubscribe=One-Click")
    }

    /// `upsertMessages` writes every column, so a writer that does not know these would blank them.
    func testASaveWithoutThemKeepsTheStoredOnes() async throws {
        let s = try await seeded()
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", listUnsubscribeHeader: "<mailto:u@x>",
                                            listUnsubscribePostHeader: "")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", subject: "changed")])
        let m = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(m?.subject, "changed")
        XCTAssertEqual(m?.listUnsubscribeHeader, "<mailto:u@x>")
        XCTAssertEqual(m?.listUnsubscribePostHeader, "")
    }

    /// The guard is per ACCOUNT: another account's message with the same id must not take these.
    func testTheGuardDoesNotLendOneAccountsHeadersToAnother() async throws {
        let s = try await seeded()
        try await s.upsertAccount(Account(id: "second", email: "b@x", sortIndex: 1))
        try await s.upsertThreads([Thread(id: "T1", accountId: "second")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", listUnsubscribeHeader: "<mailto:a@x>",
                                            listUnsubscribePostHeader: "")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", accountId: "second")])
        let b = try await s.message(id: "M1", accountId: "second")
        let a = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertNil(b?.listUnsubscribeHeader, "the second account's message took the first account's header")
        XCTAssertEqual(a?.listUnsubscribeHeader, "<mailto:a@x>")
    }

    /// A save that carries them replaces them: a re-sync is the newer truth.
    func testASaveWithThemReplacesThem() async throws {
        let s = try await seeded()
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", listUnsubscribeHeader: "<mailto:old@x>",
                                            listUnsubscribePostHeader: "")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", listUnsubscribeHeader: "",
                                            listUnsubscribePostHeader: "")])
        let m = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(m?.listUnsubscribeHeader, "")
    }

    /// Both guards at once: reply headers captured, unsubscribe not, and the other way round.
    func testEachGuardKeepsOnlyItsOwnPair() async throws {
        let s = try await seeded()
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", messageIdHeader: "<m@x>", referencesHeader: "",
                                            replyToHeader: "", listUnsubscribeHeader: "<mailto:u@x>",
                                            listUnsubscribePostHeader: "")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", messageIdHeader: "<new@x>", referencesHeader: "",
                                            replyToHeader: "")])
        var m = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(m?.messageIdHeader, "<new@x>")
        XCTAssertEqual(m?.listUnsubscribeHeader, "<mailto:u@x>")
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", listUnsubscribeHeader: "",
                                            listUnsubscribePostHeader: "")])
        m = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(m?.messageIdHeader, "<new@x>")
        XCTAssertEqual(m?.listUnsubscribeHeader, "")
    }

    func testCaptureFillsOnlyUncapturedRowsOfThatAccount() async throws {
        let s = try await seeded()
        try await s.upsertAccount(Account(id: "second", email: "b@x", sortIndex: 1))
        try await s.upsertThreads([Thread(id: "T1", accountId: "second")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"),
                                    Message(id: "M1", threadId: "T1", accountId: "second"),
                                    Message(id: "M2", threadId: "T1", listUnsubscribeHeader: "<mailto:kept@x>",
                                            listUnsubscribePostHeader: "")])
        try await s.captureListUnsubscribe(messageID: "M1", accountId: Account.migratedID,
                                           listUnsubscribe: "<https://u.example>", post: "List-Unsubscribe=One-Click")
        try await s.captureListUnsubscribe(messageID: "M2", accountId: Account.migratedID,
                                           listUnsubscribe: "<mailto:other@x>", post: "")
        let m1 = try await s.message(id: "M1", accountId: Account.migratedID)
        let m1b = try await s.message(id: "M1", accountId: "second")
        let m2 = try await s.message(id: "M2", accountId: Account.migratedID)
        XCTAssertEqual(m1?.listUnsubscribeHeader, "<https://u.example>")
        XCTAssertEqual(m1?.listUnsubscribePostHeader, "List-Unsubscribe=One-Click")
        XCTAssertNil(m1b?.listUnsubscribeHeader, "another account's row with the same id was written")
        XCTAssertEqual(m2?.listUnsubscribeHeader, "<mailto:kept@x>", "a captured header was overwritten")
    }

    /// The migration on a store that already holds mail: old rows read NULL, nothing else changes.
    func testTheMigrationLeavesExistingMailAloneAndReadsNull() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("lu-\(UUID().uuidString).sqlite").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        let queue = try DatabaseQueue(path: path)
        try MailStore.migrator.migrate(queue, upTo: "addCalendarInvites")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO thread (id, accountId) VALUES ('T1', ?)", arguments: [Account.migratedID])
            try db.execute(sql: """
                INSERT INTO message (id, threadId, subject, hasAttachments, messageIdHeader, accountId)
                VALUES ('M1', 'T1', 'kept', 0, '<m@x>', ?)
                """, arguments: [Account.migratedID])
        }
        try MailStore.migrator.migrate(queue)
        let row = try queue.read { db in
            try Row.fetchOne(db, sql: """
                SELECT subject, messageIdHeader, listUnsubscribeHeader, listUnsubscribePostHeader
                FROM message WHERE id = 'M1'
                """)
        }
        XCTAssertEqual(row?["subject"] as String?, "kept")
        XCTAssertEqual(row?["messageIdHeader"] as String?, "<m@x>")
        XCTAssertNil(row?["listUnsubscribeHeader"] as String?)
        XCTAssertNil(row?["listUnsubscribePostHeader"] as String?)
    }
}

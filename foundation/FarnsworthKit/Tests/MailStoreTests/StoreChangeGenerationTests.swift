import XCTest
import GRDB
@testable import MailStore

/// `changeGeneration` (overnight perf P5): the one signal that lets an idle sync tick skip its reloads,
/// so a write it misses is a UI that stays stale. Every kind of write the UI shows must move it; the
/// cursor, reads and rollbacks must not.
final class StoreChangeGenerationTests: XCTestCase {
    private func seeded() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "acct2", email: "two@x.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: "acct2")])
        try await s.upsertThreads([Thread(id: "t1", accountId: "acct2")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", internalDate: Date(), accountId: "acct2")])
        return s
    }

    private func moves(_ s: MailStore, _ write: () async throws -> Void, file: StaticString = #filePath,
                       line: UInt = #line) async throws {
        let before = s.changeGeneration
        try await write()
        XCTAssertGreaterThan(s.changeGeneration, before, file: file, line: line)
    }

    func testEveryKindOfShownWriteMovesIt() async throws {
        let s = try await seeded()
        try await moves(s) { try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX", accountId: "acct2")]) }
        try await moves(s) { try await s.replaceMessageLabels(forMessageIDs: ["m1"], with: [], accountId: "acct2") }
        try await moves(s) { try await s.upsertMessages([Message(id: "m2", threadId: "t1", internalDate: Date(), accountId: "acct2")]) }
        try await moves(s) { try await s.setBody(MessageBody(messageId: "m1", html: "<p>x</p>", accountId: "acct2"), messageID: "m1") }
        try await moves(s) { try await s.upsertLabels([Label(id: "Label_1", name: "Travel", type: "user", accountId: "acct2")]) }
        try await moves(s) { try await s.deleteLabel(id: "Label_1", accountId: "acct2") }
        try await moves(s) { try await s.setAccountEmail(id: "acct2", email: "renamed@x.com") }
        try await moves(s) { try await s.deleteMessages(ids: ["m2"], accountId: "acct2") }
    }

    func testTheCursorAReadAndARollbackDoNotMoveIt() async throws {
        let s = try await seeded()
        let before = s.changeGeneration
        try await s.setHistoryId("42", accountId: "acct2")
        try await s.setBackfillCompleted(accountId: "acct2", at: Date())
        _ = try await s.messages(inThread: "t1", accountId: "acct2")
        struct Abort: Error {}
        do {
            try await s.dbWriter.write { db in
                try db.execute(sql: "DELETE FROM message")
                throw Abort()
            }
        } catch is Abort {}
        XCTAssertEqual(s.changeGeneration, before)
        let kept = try await s.message(id: "m1", accountId: "acct2")
        XCTAssertNotNil(kept, "the rollback did not roll back, so this test proves nothing")
    }

    /// The truncate optimisation skips SQLite's update hook; GRDB must turn it off for observed tables.
    func testAnUnqualifiedDeleteMovesIt() async throws {
        let s = try await seeded()
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX", accountId: "acct2")])
        try await moves(s) { try await s.dbWriter.write { db in try db.execute(sql: "DELETE FROM message_label") } }
        try await moves(s) { try await s.dbWriter.write { db in try db.execute(sql: "DELETE FROM message") } }
    }

    /// The production store is a pool: the same writer, the same observer.
    func testAnOnDiskPoolCountsToo() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try MailStore.onDisk(at: dir.appendingPathComponent("m.sqlite"), queue: .ephemeral())
        let before = s.changeGeneration
        try await s.setHistoryId("1", accountId: Account.migratedID)
        XCTAssertEqual(s.changeGeneration, before)
        try await moves(s) { try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")]) }
    }
}

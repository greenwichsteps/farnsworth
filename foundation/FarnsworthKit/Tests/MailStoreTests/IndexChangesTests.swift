import XCTest
import GRDB
@testable import MailStore

/// The Spotlight change log (GRE-578): kept by the writer through TEMP triggers, so every write path
/// that changes what Spotlight should hold records the message, and nothing else does.
final class IndexChangesTests: XCTestCase {
    private func seeded() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "a@x.com", sortIndex: 1))
        try await s.upsertAccount(Account(id: "b", email: "b@x.com", sortIndex: 2))
        for acct in ["a", "b"] {
            try await s.upsertLabels(["INBOX", "UNREAD", "TRASH", "SPAM", "DRAFT"].map {
                Label(id: $0, name: $0, type: "system", accountId: acct)
            })
            try await s.upsertThreads([Thread(id: "t1", accountId: acct)])
            try await s.upsertMessages([Message(id: "m1", threadId: "t1", subject: "hi", internalDate: Date(), accountId: acct),
                                        Message(id: "m2", threadId: "t1", subject: "yo", internalDate: Date(), accountId: acct)])
        }
        return s
    }

    private func refs(_ s: MailStore) async throws -> Set<MessageRef> {
        Set(try await s.pendingIndexChanges(limit: 1000).map(\.ref))
    }

    /// Starts tracking and clears whatever the seeding recorded, so each test sees only its own write.
    private func tracking() async throws -> MailStore {
        let s = try await seeded()
        try await s.startTrackingIndexChanges()
        try await s.acknowledgeIndexChanges(try await s.pendingIndexChanges(limit: 1000))
        return s
    }

    func testNotTrackingRecordsNothing() async throws {
        let s = try await seeded()
        let pending = try await s.pendingIndexChanges(limit: 10)
        XCTAssertEqual(pending, [])
    }

    func testANewMessageIsRecorded() async throws {
        let s = try await tracking()
        try await s.upsertMessages([Message(id: "m3", threadId: "t1", internalDate: Date(), accountId: "b")])
        let got = try await refs(s)
        XCTAssertEqual(got, [MessageRef(accountId: "b", id: "m3")])
    }

    func testASubjectChangeIsRecordedButAnUnchangedUpsertIsNot() async throws {
        let s = try await tracking()
        let same = try await s.message(id: "m1", accountId: "a")!
        try await s.upsertMessages([same])
        let none = try await refs(s)
        XCTAssertEqual(none, [])
        var changed = same
        changed.subject = "changed"
        try await s.upsertMessages([changed])
        let got = try await refs(s)
        XCTAssertEqual(got, [MessageRef(accountId: "a", id: "m1")])
    }

    func testSpamTrashAndDraftInAndOutAreRecordedOtherLabelsAreNot() async throws {
        let s = try await tracking()
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "UNREAD", accountId: "a"),
                                         MessageLabel(messageId: "m1", labelId: "INBOX", accountId: "a")])
        let none = try await refs(s)
        XCTAssertEqual(none, [], "an unrelated label changes nothing Spotlight holds")
        for label in ["TRASH", "SPAM", "DRAFT"] {
            try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: label, accountId: "a")])
            let added = try await refs(s)
            XCTAssertEqual(added, [MessageRef(accountId: "a", id: "m2")], label)
            try await s.acknowledgeIndexChanges(try await s.pendingIndexChanges(limit: 10))
            try await s.replaceMessageLabels(forMessageIDs: ["m2"], with: [], accountId: "a")
            let removed = try await refs(s)
            XCTAssertEqual(removed, [MessageRef(accountId: "a", id: "m2")], label)
            try await s.acknowledgeIndexChanges(try await s.pendingIndexChanges(limit: 10))
        }
    }

    func testADeleteIsRecorded() async throws {
        let s = try await tracking()
        try await s.deleteMessages(ids: ["m2"], accountId: "b")
        let got = try await refs(s)
        XCTAssertEqual(got, [MessageRef(accountId: "b", id: "m2")])
    }

    /// Second-account fixture: the cascade from removing B names B's mail, and only B's.
    func testRemovingAnAccountRecordsExactlyItsMessages() async throws {
        let s = try await tracking()
        try await s.removeAccount(id: "b")
        let got = try await refs(s)
        XCTAssertEqual(got, [MessageRef(accountId: "b", id: "m1"), MessageRef(accountId: "b", id: "m2")])
    }

    /// Peek, then acknowledge: a ref recorded AGAIN after the peek must survive, or a change made while
    /// a batch was being indexed would be lost.
    func testAcknowledgingKeepsARefRecordedAgainAfterThePeek() async throws {
        let s = try await tracking()
        try await s.upsertMessages([Message(id: "m3", threadId: "t1", internalDate: Date(), accountId: "a")])
        let peeked = try await s.pendingIndexChanges(limit: 10)
        try await s.upsertMessageLabels([MessageLabel(messageId: "m3", labelId: "TRASH", accountId: "a")])
        try await s.acknowledgeIndexChanges(peeked)
        let got = try await refs(s)
        XCTAssertEqual(got, [MessageRef(accountId: "a", id: "m3")])
    }

    /// An outer statement's conflict clause (`INSERT OR IGNORE`, `OR REPLACE`) overrides the one a
    /// trigger body names, so a body written `INSERT OR REPLACE` would turn into `OR IGNORE` here, keep
    /// the old seq, and lose the change to the acknowledgement. The body is an upsert, which the outer
    /// clause does not touch (review M2).
    func testAReRecordedChangeSurvivesAnOuterInsertOrIgnore() async throws {
        let s = try await tracking()
        try await s.upsertMessages([Message(id: "m3", threadId: "t1", internalDate: Date(), accountId: "a")])
        let peeked = try await s.pendingIndexChanges(limit: 10)
        try await s.dbWriter.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO message_label (messageId, labelId, accountId) VALUES ('m3', 'TRASH', 'a')")
        }
        try await s.acknowledgeIndexChanges(peeked)
        let got = try await refs(s)
        XCTAssertEqual(got, [MessageRef(accountId: "a", id: "m3")])
    }

    func testAReRecordedChangeSurvivesAnOuterInsertOrReplace() async throws {
        let s = try await tracking()
        let peeked = try await s.pendingIndexChanges(limit: 10)
        XCTAssertEqual(peeked, [])
        try await s.upsertMessages([Message(id: "m3", threadId: "t1", internalDate: Date(), accountId: "a")])
        let first = try await s.pendingIndexChanges(limit: 10)
        try await s.dbWriter.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO message_label (messageId, labelId, accountId) VALUES ('m3', 'SPAM', 'a')")
        }
        try await s.acknowledgeIndexChanges(first)
        let got = try await refs(s)
        XCTAssertEqual(got, [MessageRef(accountId: "a", id: "m3")])
    }

    func testPendingIsOldestFirstAndLimited() async throws {
        let s = try await tracking()
        try await s.deleteMessages(ids: ["m2"], accountId: "a")
        try await s.deleteMessages(ids: ["m1"], accountId: "a")
        let first = try await s.pendingIndexChanges(limit: 1)
        XCTAssertEqual(first.map(\.ref), [MessageRef(accountId: "a", id: "m2")])
    }

    func testDrainingDoesNotMoveTheChangeGeneration() async throws {
        let s = try await tracking()
        try await s.deleteMessages(ids: ["m2"], accountId: "a")
        let before = s.changeGeneration
        try await s.acknowledgeIndexChanges(try await s.pendingIndexChanges(limit: 10))
        XCTAssertEqual(s.changeGeneration, before)
    }

    func testStartingTwiceIsHarmlessAndStoppingStopsRecording() async throws {
        let s = try await tracking()
        try await s.startTrackingIndexChanges()
        try await s.deleteMessages(ids: ["m2"], accountId: "a")
        let one = try await refs(s)
        XCTAssertEqual(one.count, 1)
        try await s.stopTrackingIndexChanges()
        try await s.deleteMessages(ids: ["m1"], accountId: "a")
        let none = try await s.pendingIndexChanges(limit: 10)
        XCTAssertEqual(none, [])
        try await s.stopTrackingIndexChanges()   // twice is harmless too
    }

    /// The on-disk store is a pool: the triggers must live on its one writer connection, and the
    /// readers' connections must not need them.
    func testTrackingWorksOnAnOnDiskPool() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fw-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try MailStore.onDisk(at: dir.appendingPathComponent("mail.sqlite"), queue: .ephemeral())
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.startTrackingIndexChanges()
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", internalDate: Date())])
        _ = try await s.message(id: "m1")   // a reader connection
        try await s.upsertMessages([Message(id: "m2", threadId: "t1", internalDate: Date())])
        let got = try await refs(s)
        XCTAssertEqual(got, [MessageRef(accountId: Account.migratedID, id: "m1"),
                             MessageRef(accountId: Account.migratedID, id: "m2")])
    }

    // MARK: Backfill read

    func testIndexingPagesCoverEveryAccountNewestFirstWithoutRepeats() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "a@x.com", sortIndex: 1))
        try await s.upsertAccount(Account(id: "b", email: "b@x.com", sortIndex: 2))
        var expected: [MessageRef] = []
        for acct in ["a", "b"] { try await s.upsertThreads([Thread(id: "t", accountId: acct)]) }
        for i in 0..<8 {
            let acct = i % 2 == 0 ? "a" : "b"
            // Two messages share each date, so the id tiebreak is exercised.
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t",
                                                internalDate: Date(timeIntervalSince1970: Double(i / 2)), accountId: acct)])
            expected.append(MessageRef(accountId: acct, id: "m\(i)"))
        }
        try await s.upsertMessages([Message(id: "undated", threadId: "t", internalDate: nil, accountId: "a")])
        var cursor: IndexCursor?
        var seen: [MessageRef] = []
        while true {
            let page = try await s.messageSummariesForIndexing(olderThan: cursor, limit: 3)
            seen += page.map { MessageRef(accountId: $0.accountId, id: $0.id) }
            guard page.count == 3, let last = page.last, let date = last.date else { break }
            cursor = IndexCursor(date: date, id: last.id)
        }
        XCTAssertEqual(seen, expected.reversed())
    }

    func testIndexingPageCarriesEachMessagesOwnLabels() async throws {
        let s = try await seeded()
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "TRASH", accountId: "a")])
        let page = try await s.messageSummariesForIndexing(olderThan: nil, limit: 10)
        XCTAssertEqual(page.count, 4)
        let a1 = page.first { $0.accountId == "a" && $0.id == "m1" }
        let b1 = page.first { $0.accountId == "b" && $0.id == "m1" }
        XCTAssertEqual(a1?.labelIds, ["TRASH"])
        XCTAssertEqual(b1?.labelIds, [])
    }
}

/// macOS 26 and earlier ship a SQLite that refuses `INSERT INTO temp.x` inside a trigger ("qualified table names
/// are not allowed"); macOS 27's accepts it, so no test on a macOS 27 Mac saw it, and Spotlight held nothing on an
/// older one (found by the GitHub-hosted run, 2026-12-20). Checked on the text, so it fails on every macOS.
final class IndexTriggerPortabilityTests: XCTestCase {
    func testNoTriggerBodyWritesToAQualifiedTable() {
        let bodies = MailStore.indexTrackingSQL.components(separatedBy: "BEGIN ").dropFirst()
            .map { $0.components(separatedBy: "END;")[0] }
        XCTAssertEqual(bodies.count, 5, "found every trigger")
        for body in bodies {
            XCTAssertNil(body.range(of: #"(INTO|UPDATE|DELETE FROM)\s+\w+\."#, options: .regularExpression), body)
        }
    }
}

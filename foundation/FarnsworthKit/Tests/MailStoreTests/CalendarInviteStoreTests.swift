import XCTest
import GRDB
@testable import MailStore

/// GRE-382: an invitation kept with its body, and the query that finds its other versions.
final class CalendarInviteStoreTests: XCTestCase {
    func testInviteSequencesAreThisAccountsAndThisUIDsOnly() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "b", email: "b@example.com", sortIndex: 1))
        let day1 = Date(timeIntervalSince1970: 86_400), day2 = Date(timeIntervalSince1970: 2 * 86_400)
        for (acct, tid) in [(Account.migratedID, "T1"), ("b", "T2")] {
            try await s.upsertThreads([Thread(id: tid, accountId: acct)])
        }
        try await s.upsertMessages([
            Message(id: "m1", threadId: "T1", internalDate: day1, accountId: Account.migratedID),
            Message(id: "m2", threadId: "T1", internalDate: day2, accountId: Account.migratedID),
            Message(id: "m3", threadId: "T1", accountId: Account.migratedID),
            Message(id: "m4", threadId: "T2", accountId: "b"),
        ])
        func body(_ id: String, _ acct: String, _ uid: String, _ seq: Int) -> MessageBody {
            MessageBody(messageId: id, accountId: acct, calendar: "x", calendarUID: uid, calendarSequence: seq)
        }
        try await s.setBody(body("m1", Account.migratedID, "u1", 0), messageID: "m1")
        try await s.setBody(body("m2", Account.migratedID, "u1", 2), messageID: "m2")
        try await s.setBody(body("m3", Account.migratedID, "u2", 5), messageID: "m3")
        try await s.setBody(body("m4", "b", "u1", 9), messageID: "m4")

        let seqs = try await s.inviteSequences(accountId: Account.migratedID, uid: "u1")
        XCTAssertEqual(Set(seqs.map(\.messageId)), ["m1", "m2"])
        XCTAssertEqual(seqs.first { $0.messageId == "m2" }?.sequence, 2)
        XCTAssertEqual(seqs.first { $0.messageId == "m2" }?.internalDate, day2)
        let other = try await s.inviteSequences(accountId: "b", uid: "u1")
        XCTAssertEqual(other.map(\.messageId), ["m4"])
    }

    func testTheCatchUpRule() {
        let now = Date()
        var b = MessageBody(messageId: "m")
        XCTAssertTrue(b.needsCalendarCheck(internalDate: now.addingTimeInterval(-86_400), now: now))
        XCTAssertFalse(b.needsCalendarCheck(internalDate: now.addingTimeInterval(-61 * 86_400), now: now))
        XCTAssertFalse(b.needsCalendarCheck(internalDate: nil, now: now), "no date, no call")
        b.calendarCheckedAt = now
        XCTAssertFalse(b.needsCalendarCheck(internalDate: now, now: now))
    }

    /// The migration on a store that already holds mail: the body survives, the four columns read NULL.
    func testTheMigrationKeepsExistingBodiesAndReadsNull() throws {
        let queue = try DatabaseQueue()
        try MailStore.migrator.migrate(queue, upTo: "addContacts")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO thread (id, accountId) VALUES ('T1', ?)", arguments: [Account.migratedID])
            try db.execute(sql: "INSERT INTO message (id, threadId, hasAttachments, accountId) VALUES ('M1', 'T1', 0, ?)",
                           arguments: [Account.migratedID])
            try db.execute(sql: "INSERT INTO message_body (messageId, accountId, plain, cachedAt) VALUES ('M1', ?, 'kept', ?)",
                           arguments: [Account.migratedID, Date()])
        }
        try MailStore.migrator.migrate(queue)
        let row = try queue.read { db in
            try Row.fetchOne(db, sql: "SELECT plain, calendar, calendarUID, calendarSequence, calendarCheckedAt FROM message_body WHERE messageId = 'M1'")
        }
        XCTAssertEqual(row?["plain"] as String?, "kept")
        XCTAssertNil(row?["calendar"] as String?)
        XCTAssertNil(row?["calendarUID"] as String?)
        XCTAssertNil(row?["calendarSequence"] as Int?)
        XCTAssertNil(row?["calendarCheckedAt"] as Date?)
    }
}

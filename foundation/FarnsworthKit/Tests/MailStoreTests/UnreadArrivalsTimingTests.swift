import XCTest
import GRDB
@testable import MailStore

/// What notifications ask on EVERY sync, every 15 seconds (review, 2026-09-30): unread arrivals since
/// a RECENT watermark, which is the real shape (`PerfBudgetTests` asks from `.distantPast`, which
/// returns every unread row under any plan and so cannot tell a good plan from a bad one).
final class UnreadArrivalsTimingTests: XCTestCase {
    func testArrivalsSinceARecentWatermarkStayCheapOnALargeStore() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("farnsworth-arrivals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try MailStore.onDisk(at: dir.appendingPathComponent("mail.sqlite"), queue: .ephemeral())
        let b = "second"
        try await s.upsertAccount(Account(id: b, email: "b@x.com", sortIndex: 1))
        for (account, count) in [(Account.migratedID, 60_000), (b, 2_000)] {
            try await s.upsertLabels(["INBOX", "UNREAD", "Label_1"].map {
                Label(id: $0, name: $0, type: "system", accountId: account)
            })
            try await s.upsertThreads((0..<(count / 4)).map { Thread(id: "t\($0)", accountId: account) })
            try await s.upsertMessages((0..<count).map { i in
                Message(id: "m\(i)", threadId: "t\(i / 4)", sender: "p@x.com", subject: "s",
                        internalDate: Date(timeIntervalSince1970: Double(i)), accountId: account)
            })
            var links: [MessageLabel] = []
            for i in 0..<count {
                links.append(MessageLabel(messageId: "m\(i)", labelId: i % 4 == 0 ? "Label_1" : "INBOX", accountId: account))
                if i % 3 == 0 { links.append(MessageLabel(messageId: "m\(i)", labelId: "UNREAD", accountId: account)) }
            }
            try await s.upsertMessageLabels(links)
        }
        let accounts: Set<String> = [Account.migratedID, b]
        let watermark = Date(timeIntervalSince1970: 59_990)   // the last ten seconds of mail

        var ms: [String: Int] = [:]
        for (name, read) in [
            ("inbox", { try await s.unreadInboxMessages(arrivedAfter: watermark, accounts: accounts) }),
            ("allMail", { try await s.unreadMessages(arrivedAfter: watermark, accounts: accounts) }),
        ] as [(String, () async throws -> [MessageSummary])] {
            _ = try await read()                     // warm
            let started = Date()
            let rows = try await read()
            ms[name] = Int(Date().timeIntervalSince(started) * 1000)
            XCTAssertFalse(rows.isEmpty, name)
        }
        print("arrivals since a recent watermark over 62,000 messages: \(ms)")
        // Measured 2026-09-30 on this fixture: 141 / 91 ms before the arrivals read, which scanned
        // every label row for UNREAD. The plan test below is the guard against that regression; this is
        // only a catastrophe bound, since 60 ms failed on a stalled CI runner (build 6's public CI).
        XCTAssertLessThan(ms["inbox"] ?? .max, 1000)
        XCTAssertLessThan(ms["allMail"] ?? .max, 1000)
    }

    /// The statement that runs, on an empty store (a plan is a schema fact): the date index drives,
    /// and nothing scans `message_label` to materialise a label set.
    func testTheArrivalsReadWalksTheDateIndexAndScansNoLabels() async throws {
        let s = try MailStore()
        let accounts: Set<String> = [Account.migratedID, "second"]
        let inbox = MailStore.inboxMessageFilter(InboxSplit(splitOut: [:]), accounts: accounts, correlated: true)
        let filter = "\(inbox.sql) AND \(MailStore.labelled("'UNREAD'", correlated: true))"
        let scope = MailStore.accountScope(accounts, column: "+m.accountId")
        let sql = MailStore.arrivalRowsSQL(where: filter, scope: scope.clause)
        let args = StatementArguments([Date()]) + StatementArguments(scope.arguments) + StatementArguments(inbox.arguments)
        let plan = try await s.dbWriter.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: args)
                .map { ($0["detail"] as String?) ?? "" }.joined(separator: " | ")
        }
        XCTAssertTrue(plan.contains("message_on_internalDate"), plan)
        XCTAssertFalse(plan.contains("SCAN x"), "a label set is materialised by a scan: \(plan)")
        XCTAssertFalse(plan.contains("TEMP B-TREE"), plan)

        let allMail = MailStore.arrivalRowsSQL(where: MailStore.allMailArrivalsFilter, scope: scope.clause)
        let allMailPlan = try await s.dbWriter.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(allMail)",
                             arguments: StatementArguments([Date()]) + StatementArguments(scope.arguments))
                .map { ($0["detail"] as String?) ?? "" }.joined(separator: " | ")
        }
        XCTAssertTrue(allMailPlan.contains("message_on_internalDate"), allMailPlan)
        XCTAssertFalse(allMailPlan.contains("SCAN x"), "a label set is materialised by a scan: \(allMailPlan)")
    }
}

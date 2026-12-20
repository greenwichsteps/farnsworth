import XCTest
import GRDB
@testable import MailStore

/// GRE-529: a limited All Mail page is chosen by walking the date index (`newestAllMailThreads`), and it
/// must be EXACTLY the page the aggregate chose. The aggregate path is kept, unlimited and as the
/// fallback, so it is the oracle here: every page is compared whole, summary for summary.
///
/// The generated mailboxes are shaped by the walk's three hard cases: dates drawn from a few values so
/// ties straddle every page boundary; spam that sets a thread's date while an older message admits it,
/// and threads that are spam throughout; messages with no date. Two accounts reuse the same thread ids,
/// so a pair confused with a bare id would show. A seeded generator keeps every run identical.
final class AllMailWalkParityTests: XCTestCase {
    private let a = Account.migratedID
    private let b = "second"

    /// A small deterministic generator (an LCG): the fixtures are random-shaped but reproducible.
    private struct Seeded {
        var state: UInt64
        mutating func next(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(n))
        }
    }

    private func mailbox(seed: UInt64) async throws -> MailStore {
        let s = try MailStore()
        for (index, account) in [a, b].enumerated() {
            try await s.upsertAccount(Account(id: account, email: "\(account)@x.com", sortIndex: index))
            try await s.upsertLabels(["INBOX", "TRASH", "SPAM", "UNREAD"].map {
                Label(id: $0, name: $0, type: "system", accountId: account)
            })
        }
        var rng = Seeded(state: seed)
        var labels: [(String, String, String)] = []   // (messageId, labelId, accountId)
        var n = 0
        for account in [a, b] {
            for t in 0..<180 {
                let thread = String(format: "t%03d", t)   // the same ids in both accounts
                try await s.upsertThreads([Thread(id: thread, accountId: account)])
                let shape = rng.next(20)                    // 0: all spam, 1: spam newest over older mail
                let count = 1 + rng.next(4)
                var messages: [Message] = []
                for k in 0..<count {
                    let id = "m\(n)"; n += 1
                    // Few distinct dates, so equal dates meet at every boundary; an occasional none.
                    let date: Date? = rng.next(40) == 0 ? nil
                        : Date(timeIntervalSince1970: 1_000 + Double(rng.next(25)) * 60 + (shape == 1 ? Double(k) : 0))
                    messages.append(Message(id: id, threadId: thread, sender: "s\(rng.next(3))@x.com",
                                            subject: "subj \(id)", snippet: "snip \(id)", internalDate: date,
                                            accountId: account))
                    let newest = k == count - 1
                    if shape == 0 || (shape == 1 && newest) || rng.next(10) == 0 { labels.append((id, "SPAM", account)) }
                    if rng.next(10) == 0 { labels.append((id, "TRASH", account)) }
                    if rng.next(3) == 0 { labels.append((id, "UNREAD", account)) }
                }
                try await s.upsertMessages(messages)
            }
        }
        let rows = labels
        try await s.dbWriter.write { db in
            for (message, label, account) in rows {
                try db.execute(sql: """
                    INSERT INTO message_label (messageId, labelId, accountId) VALUES (?, ?, ?) ON CONFLICT DO NOTHING
                    """, arguments: [message, label, account])
            }
        }
        return s
    }

    func testTheWalkChoosesExactlyThePageTheAggregateChose() async throws {
        for seed: UInt64 in [1, 29, 4_242] {
            let s = try await mailbox(seed: seed)
            for scope: Set<String> in [[a, b], [b]] {
                for limit in [1, 2, 5, 17, 60, 150, 250, 300, 301, 1_000] {
                    let walked = try await s.threadSummariesAllMail(accounts: scope, limit: limit)
                    let aggregated = try await s.summariesViaSQL(threadIDsSQL: MailStore.allMailThreadIDsSQL,
                                                                 arguments: [], accounts: scope, limit: limit)
                    XCTAssertEqual(walked, aggregated, "seed \(seed), scope \(scope.sorted()), limit \(limit)")
                }
            }
        }
    }

    /// The comparison above would pass trivially if every page fell back to the aggregate. Pages
    /// smaller than the mailbox must be the walk's own.
    func testThoseComparisonsWereTheWalksOwnPages() async throws {
        let s = try await mailbox(seed: 29)
        let both: Set<String> = [a, b]
        for limit in [1, 17, 150, 300] {
            let refs = try await s.dbWriter.read { db in
                try MailStore.newestAllMailThreads(db, accounts: both, limit: limit)
            }
            XCTAssertEqual(refs?.count, limit, "limit \(limit) should be decided by the walk")
        }
    }

    /// A thread whose NEWEST message is spam lists at that message's date when an older one admits it,
    /// and a thread that is spam throughout does not list at all. Pinned to absolute answers, because
    /// the parity test would pass if both paths got this wrong the same way.
    func testSpamDatesAThreadButDoesNotAdmitIt() async throws {
        let s = try MailStore()
        try await s.upsertLabels(["SPAM"].map { Label(id: $0, name: $0, type: "system") })
        try await s.upsertThreads([Thread(id: "mixed"), Thread(id: "spam"), Thread(id: "plain")])
        try await s.upsertMessages([
            Message(id: "old", threadId: "mixed", internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "new", threadId: "mixed", internalDate: Date(timeIntervalSince1970: 900)),
            Message(id: "junk", threadId: "spam", internalDate: Date(timeIntervalSince1970: 800)),
            Message(id: "p", threadId: "plain", internalDate: Date(timeIntervalSince1970: 500)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "new", labelId: "SPAM"),
                                         MessageLabel(messageId: "junk", labelId: "SPAM")])
        let page = try await s.threadSummariesAllMail(accounts: [Account.migratedID], limit: 2)
        XCTAssertEqual(page.map(\.id), ["mixed", "plain"])
        XCTAssertEqual(page.first?.latestDate, Date(timeIntervalSince1970: 900))
    }
}

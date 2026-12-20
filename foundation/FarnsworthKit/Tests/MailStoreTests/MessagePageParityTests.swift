import XCTest
import GRDB
@testable import MailStore

/// Every unthreaded list (Messages mode, GRE-448), checked row for row against an oracle written in
/// Swift from the raw tables: the same messages, in the same order, each with exactly its own labels.
///
/// Written before the 2026-10-14 page rewrite (store audit F1), which changed HOW a page is read: the
/// row query's account scope became `+m.accountId` so the date index can drive it, and the labels are
/// read by the page's own (account, id) pairs instead of by re-running the whole filter. Neither may
/// change WHAT is read, and this is where that is held. It passes on the code before the rewrite too.
///
/// Two accounts, because a single-account fixture cannot see the scope (the repo rule): they share
/// message ids `m0`...`m29` on purpose, with different labels, so a label read that matched the bare id
/// would give one account's copy the other's labels. Dates tie within an account (broken by id) and
/// across accounts with different ids, and a few are NULL (last). No two rows share both date and id,
/// the one case the ordering leaves to SQLite.
final class MessagePageParityTests: XCTestCase {
    private let a = Account.migratedID
    private let b = "second"
    private static let labels = ["INBOX", "UNREAD", "TRASH", "SPAM", "STARRED", "IMPORTANT", "SENT", "Label_1",
                                 "CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS",
                                 "CATEGORY_UPDATES", "CATEGORY_FORUMS"]
    private static let categories = ["CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS",
                                     "CATEGORY_UPDATES", "CATEGORY_FORUMS"]

    /// A deterministic, unpatterned label set for message `i` of an account.
    private static func labels(_ i: Int, seed: Int) -> [String] {
        let h = (i &* 2_654_435_761 &+ seed &* 40_503) & 0x7fff_ffff
        var out: [String] = []
        if h % 3 == 0 { out.append("INBOX") }
        if h % 4 == 1 { out.append("UNREAD") }
        if h % 7 == 0 { out.append("TRASH") }
        if h % 11 == 3 { out.append("SPAM") }
        if h % 2 == 0 { out.append("IMPORTANT") }
        if h % 5 == 2 { out.append("Label_1") }
        if h % 9 == 4 { out.append("STARRED") }
        if h % 13 == 6 { out.append("SENT") }
        if (h / 7) % 6 < 5 { out.append(categories[(h / 7) % 6]) }
        return out
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        for (index, account) in [a, b].enumerated() {
            try await s.upsertAccount(Account(id: account, email: "\(account)@x.com", sortIndex: index))
            try await s.upsertLabels(Self.labels.map { Label(id: $0, name: $0, type: "system", accountId: account) })
        }
        // Account A: m0...m39, three to a date, the last three undated.
        // Account B: m0...m29 (A's ids, dated between A's) and x0...x9 (on A's very dates, so a tie
        // across accounts is broken by id), x9 undated.
        var rows: [(account: String, id: String, date: Double?, labels: [String])] = []
        for i in 0..<40 {
            rows.append((a, "m\(i)", i >= 37 ? nil : Double(i / 3) * 10, Self.labels(i, seed: 1)))
        }
        for i in 0..<30 {
            rows.append((b, "m\(i)", Double(i / 3) * 10 + 5, Self.labels(i, seed: 2)))
        }
        for i in 0..<10 {
            rows.append((b, "x\(i)", i == 9 ? nil : Double(i) * 10, Self.labels(i, seed: 3)))
        }
        for row in rows {
            let thread = "t\(row.id.dropFirst().prefix(1))"
            try await s.upsertThreads([Thread(id: thread, accountId: row.account)])
            try await s.upsertMessages([Message(id: row.id, threadId: thread, sender: "\(row.id)@x.com",
                                                subject: "\(row.account) \(row.id)", snippet: "s \(row.id)",
                                                internalDate: row.date.map(Date.init(timeIntervalSince1970:)),
                                                hasAttachments: row.id.hasSuffix("3"), accountId: row.account)])
            try await s.upsertMessageLabels(row.labels.map {
                MessageLabel(messageId: row.id, labelId: $0, accountId: row.account)
            })
        }
        return s
    }

    /// Every message in the store with its labels, read plainly: the oracle's raw material.
    private func everything(_ s: MailStore) async throws -> [MessageSummary] {
        try await s.dbWriter.read { db in
            var labels: [String: Set<String>] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT accountId, messageId, labelId FROM message_label") {
                let account: String = row["accountId"], id: String = row["messageId"], label: String = row["labelId"]
                labels["\(account)/\(id)", default: []].insert(label)
            }
            return try Message.fetchAll(db).map { m in
                MessageSummary(accountId: m.accountId, id: m.id, threadId: m.threadId, subject: m.subject,
                               sender: m.sender, snippet: m.snippet, date: m.internalDate,
                               labelIds: labels["\(m.accountId)/\(m.id)"] ?? [], hasAttachments: m.hasAttachments)
            }
        }
    }

    /// The oracle: `keep` within `accounts`, newest first, ties by id descending, undated last; then
    /// the first `limit`.
    private func expected(_ all: [MessageSummary], _ accounts: Set<String>, limit: Int?,
                          _ keep: (MessageSummary) -> Bool) -> [MessageSummary] {
        let sorted = all.filter { accounts.contains($0.accountId) && keep($0) }.sorted { x, y in
            switch (x.date, y.date) {
            case let (l?, r?) where l != r: return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            default: return x.id > y.id
            }
        }
        return limit.map { Array(sorted.prefix(max(0, $0))) } ?? sorted
    }

    private var scopes: [Set<String>] { [[a], [b], [a, b], []] }
    private let limits: [Int?] = [nil, 0, 1, 7, 30, 1_000]

    private func check(_ name: String, _ actual: [MessageSummary], _ wanted: [MessageSummary],
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.map { "\($0.accountId)/\($0.id)" }, wanted.map { "\($0.accountId)/\($0.id)" },
                       "\(name): rows or order differ", file: file, line: line)
        XCTAssertEqual(actual, wanted, "\(name): a row's fields or labels differ", file: file, line: line)
    }

    func testTheFixtureHasTheShapesThisDependsOn() async throws {
        let all = try await everything(try await store())
        XCTAssertEqual(all.count, 80)
        // A shared id with different labels in each account, and some of every label used below.
        let pairs = Dictionary(grouping: all, by: \.id).values.filter { $0.count == 2 }
        XCTAssertTrue(pairs.contains { $0[0].labelIds != $0[1].labelIds })
        XCTAssertTrue(all.contains { $0.labelIds.isEmpty }, "a message with no labels at all")
        for label in ["INBOX", "TRASH", "SPAM", "IMPORTANT", "Label_1", "CATEGORY_SOCIAL", "CATEGORY_PERSONAL"] {
            XCTAssertTrue(all.contains { $0.accountId == a && $0.labelIds.contains(label) }, label)
            XCTAssertTrue(all.contains { $0.accountId == b && $0.labelIds.contains(label) }, label)
        }
    }

    func testAllMailMatchesTheOracle() async throws {
        let s = try await store()
        let all = try await everything(s)
        for scope in scopes {
            for limit in limits {
                let got = try await s.messageSummariesAllMail(accounts: scope, limit: limit)
                check("All Mail \(scope.sorted()) limit \(String(describing: limit))", got,
                      expected(all, scope, limit: limit) { $0.labelIds.isDisjoint(with: ["TRASH", "SPAM"]) })
            }
        }
    }

    func testEveryLabelMailboxMatchesTheOracle() async throws {
        let s = try await store()
        let all = try await everything(s)
        for label in ["INBOX", "IMPORTANT", "TRASH", "SPAM", "Label_1", "STARRED", "SENT", "CATEGORY_SOCIAL", "Label_none"] {
            for scope in scopes {
                for limit in limits {
                    let got = try await s.messageSummaries(inLabel: label, accounts: scope, limit: limit)
                    check("\(label) \(scope.sorted()) limit \(String(describing: limit))", got,
                          expected(all, scope, limit: limit) {
                              $0.labelIds.contains(label) && (label == "TRASH" || !$0.labelIds.contains("TRASH"))
                          })
                }
            }
        }
    }

    func testTheInboxSplitAndUnsplitMatchesTheOracle() async throws {
        let s = try await store()
        let all = try await everything(s)
        func inbox(_ hidden: [String: Set<String>]) -> (MessageSummary) -> Bool {
            { m in
                m.labelIds.contains("INBOX") && !m.labelIds.contains("TRASH")
                    && m.labelIds.isDisjoint(with: hidden[m.accountId] ?? [])
            }
        }
        for scope in scopes {
            for limit in limits {
                let got = try await s.messageSummariesInInbox(accounts: scope, limit: limit)
                check("Inbox unsplit \(scope.sorted()) limit \(String(describing: limit))", got,
                      expected(all, scope, limit: limit, inbox([:])))
            }
        }
        // Account B splits Social and Promotions out; A keeps everything in its Inbox.
        try await s.saveAccountSetup(id: b, nickname: nil, categorizedInbox: true,
                                     splitCategories: [.social, .promotions], completedAt: Date())
        let hidden: [String: Set<String>] = [b: ["CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS"]]
        for scope in scopes {
            for limit in limits {
                let got = try await s.messageSummariesInInbox(accounts: scope, limit: limit)
                check("Inbox split \(scope.sorted()) limit \(String(describing: limit))", got,
                      expected(all, scope, limit: limit, inbox(hidden)))
            }
        }
    }

    /// Mirrors today's rules exactly, including one asymmetry: Primary has no trash exclusion of its own
    /// (`messageSummaries(inCategory: .primary)`), while the other tabs carry the Inbox's.
    func testEveryCategoryTabMatchesTheOracle() async throws {
        let s = try await store()
        let all = try await everything(s)
        let others: Set<String> = ["CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"]
        for category in MailCategory.allCases {
            for scope in scopes {
                for limit in limits {
                    let got = try await s.messageSummaries(inCategory: category, accounts: scope, limit: limit)
                    check("\(category) \(scope.sorted()) limit \(String(describing: limit))", got,
                          expected(all, scope, limit: limit) { m in
                              guard m.labelIds.contains("INBOX") else { return false }
                              if category == .primary { return m.labelIds.isDisjoint(with: others) }
                              return m.labelIds.contains(category.labelID) && !m.labelIds.contains("TRASH")
                          })
                }
            }
        }
    }

    /// Search results in Messages mode: exactly the pairs asked for, within the scope, newest first.
    func testRefsMatchTheOracle() async throws {
        let s = try await store()
        let all = try await everything(s)
        let refs = [MessageRef(accountId: a, id: "m4"), MessageRef(accountId: b, id: "m4"),
                    MessageRef(accountId: b, id: "x2"), MessageRef(accountId: a, id: "x2"),   // A has no x2
                    MessageRef(accountId: a, id: "m38"), MessageRef(accountId: b, id: "x9"),
                    MessageRef(accountId: a, id: "m12"), MessageRef(accountId: "gone", id: "m1")]
        let wanted = Set(refs)
        for scope in scopes {
            let got = try await s.messageSummaries(refs: refs, accounts: scope)
            check("refs \(scope.sorted())", got, expected(all, scope, limit: nil) {
                wanted.contains(MessageRef(accountId: $0.accountId, id: $0.id))
            })
        }
    }
}

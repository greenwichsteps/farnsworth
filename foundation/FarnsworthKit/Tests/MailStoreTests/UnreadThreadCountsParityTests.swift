import XCTest
import GRDB
@testable import MailStore

/// `unreadThreadCounts` against the badge rule computed in Swift from the raw rows (store audit F2,
/// 2026-10-15). Written BEFORE the query was rewritten to count outward from the unread threads, and
/// passing on both shapes: the rewrite is a speed change and must not move a single badge.
///
/// The rule, as `unreadThreadCountsSQL` documents it, per `(accountId, threadId)` pair:
/// - any label but `UNREAD` and `TRASH`: the thread counts once when a NON-trashed message carries the
///   label and a NON-trashed message (the same one or another) is unread;
/// - `TRASH`: the thread counts once when a message carries `TRASH` and ANY message is unread, trashed
///   or not (Trash lists a thread because a message is trashed);
/// - `SPAM` is an ordinary label here: nothing excludes it, so unread spam badges Spam;
/// - `UNREAD` itself is never a key.
///
/// The fixture is two accounts whose thread and message ids COLLIDE, scoped one at a time and both at
/// once: a fixture matching the default scope cannot see a scoping defect.
final class UnreadThreadCountsParityTests: XCTestCase {
    private static let second = "second"
    private static let labels = ["INBOX", "UNREAD", "TRASH", "SPAM", "STARRED", "IMPORTANT", "SENT", "DRAFT",
                                 "CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES",
                                 "CATEGORY_FORUMS", "Label_A", "Label_B"]

    private func emptyStore() async throws -> MailStore {
        let s = try MailStore()
        for (i, id) in [Account.migratedID, Self.second].enumerated() {
            try await s.upsertAccount(Account(id: id, email: "\(id)@x.com", sortIndex: i))
            try await s.upsertLabels(Self.labels.map {
                Label(id: $0, name: $0, type: $0.hasPrefix("Label_") ? "user" : "system", accountId: id)
            })
        }
        return s
    }

    private func add(_ s: MailStore, account: String, thread: String, message: String,
                     labels: [String], at seconds: TimeInterval = 1) async throws {
        try await s.upsertThreads([Thread(id: thread, accountId: account)])
        try await s.upsertMessages([Message(id: message, threadId: thread,
                                            internalDate: Date(timeIntervalSince1970: seconds), accountId: account)])
        try await s.upsertMessageLabels(labels.map { MessageLabel(messageId: message, labelId: $0, accountId: account) })
    }

    /// A deterministic random mailbox: `threads` threads of 1 to 4 messages per account, each message
    /// a random subset of `labels`, with UNREAD, TRASH and SPAM common enough that every mix occurs.
    /// Both accounts use the same `t<n>` / `m<n>` ids.
    private func randomStore(seed: UInt64, threads: Int = 60) async throws -> MailStore {
        let s = try await emptyStore()
        var rng = seed
        func next(_ n: Int) -> Int {   // SplitMix64, so a failure reproduces from its seed
            rng &+= 0x9E37_79B9_7F4A_7C15
            var z = rng
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Int((z ^ (z >> 31)) % UInt64(n))
        }
        for account in [Account.migratedID, Self.second] {
            var messageNo = 0
            for t in 0..<threads {
                for _ in 0..<(1 + next(4)) {
                    var ls: [String] = []
                    if next(3) == 0 { ls.append("UNREAD") }
                    if next(6) == 0 { ls.append("TRASH") }
                    if next(8) == 0 { ls.append("SPAM") }
                    for l in ["INBOX", "STARRED", "IMPORTANT", "SENT", "DRAFT", "Label_A", "Label_B"] where next(4) == 0 {
                        ls.append(l)
                    }
                    // At most one category, as Gmail assigns them, and sometimes none.
                    let category = next(7)
                    if category < 5 {
                        ls.append(["CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS",
                                   "CATEGORY_UPDATES", "CATEGORY_FORUMS"][category])
                    }
                    try await add(s, account: account, thread: "t\(t)", message: "m\(messageNo)",
                                  labels: ls, at: TimeInterval(messageNo))
                    messageNo += 1
                }
            }
        }
        return s
    }

    /// Each in-scope `(account, thread)` pair's messages, as their label sets, from the raw rows.
    private func threadsByPair(_ s: MailStore, accounts: Set<String>) async throws -> [String: (account: String, messages: [Set<String>])] {
        // Plain string triples, read in one transaction: `Row` is not `Sendable`.
        let (messages, links) = try await s.dbWriter.read { db in
            (try Row.fetchAll(db, sql: "SELECT accountId, id, threadId FROM message")
                .map { [$0["accountId"] as String, $0["id"] as String, $0["threadId"] as String] },
             try Row.fetchAll(db, sql: "SELECT accountId, messageId, labelId FROM message_label")
                .map { [$0["accountId"] as String, $0["messageId"] as String, $0["labelId"] as String] })
        }
        var labelsOf: [String: Set<String>] = [:]   // "account|message" -> labels
        for r in links { labelsOf["\(r[0])|\(r[1])", default: []].insert(r[2]) }
        var threads: [String: (account: String, messages: [Set<String>])] = [:]  // "account|thread"
        for r in messages where accounts.contains(r[0]) {
            threads["\(r[0])|\(r[2])", default: (r[0], [])].messages.append(labelsOf["\(r[0])|\(r[1])"] ?? [])
        }
        return threads
    }

    /// The rule above, in Swift, over every row of `message` and `message_label`.
    private func oracle(_ s: MailStore, accounts: Set<String>) async throws -> [String: Int] {
        var counts: [String: Int] = [:]
        for (_, msgs) in try await threadsByPair(s, accounts: accounts).values {
            let live = msgs.filter { !$0.contains("TRASH") }
            let liveUnread = live.contains { $0.contains("UNREAD") }
            let anyUnread = msgs.contains { $0.contains("UNREAD") }
            var badged: Set<String> = []
            if anyUnread, msgs.contains(where: { $0.contains("TRASH") }) { badged.insert("TRASH") }
            if liveUnread {
                for m in live { badged.formUnion(m.subtracting(["UNREAD", "TRASH"])) }
            }
            for l in badged { counts[l, default: 0] += 1 }
        }
        return counts
    }

    /// The split-Inbox badge's rule: a thread counts when a NON-trashed message carries INBOX and no
    /// category its OWN account splits out, and a non-trashed message is unread.
    private func splitInboxOracle(_ s: MailStore, accounts: Set<String>, split: [String: Set<String>]) async throws -> Int {
        var n = 0
        for (account, msgs) in try await threadsByPair(s, accounts: accounts).values {
            let live = msgs.filter { !$0.contains("TRASH") }
            let hidden = split[account] ?? []
            if live.contains(where: { $0.contains("UNREAD") }),
               live.contains(where: { $0.contains("INBOX") && $0.isDisjoint(with: hidden) }) { n += 1 }
        }
        return n
    }

    private var scopes: [(String, Set<String>)] {
        [("first", [Account.migratedID]), ("second", [Self.second]), ("both", [Account.migratedID, Self.second])]
    }

    func testRandomMailboxesMatchTheRuleForEveryLabelAndScope() async throws {
        for seed: UInt64 in [1, 2, 3, 0xF00D] {
            let s = try await randomStore(seed: seed)
            var sawEveryKind = Set<String>()
            for (name, scope) in scopes {
                let got = try await s.unreadThreadCounts(accounts: scope)
                let want = try await oracle(s, accounts: scope)
                XCTAssertEqual(got, want, "seed \(seed), scope \(name)")
                // The split-Inbox badge shares `unreadLiveCTE`; with nothing split it IS the INBOX badge.
                let inbox = try await s.unreadInboxThreadCount(accounts: scope)
                XCTAssertEqual(inbox, want["INBOX"] ?? 0, "split-Inbox badge, seed \(seed), scope \(name)")
                sawEveryKind.formUnion(got.keys)
            }
            // Split on, a different split per account: the first hides Social and Promotions, the
            // second only Updates.
            try await s.saveAccountSetup(id: Account.migratedID, nickname: nil, categorizedInbox: true,
                                         splitCategories: [.social, .promotions], completedAt: Date())
            try await s.saveAccountSetup(id: Self.second, nickname: nil, categorizedInbox: true,
                                         splitCategories: [.updates], completedAt: Date())
            let split = [Account.migratedID: Set(["CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS"]),
                         Self.second: Set(["CATEGORY_UPDATES"])]
            for (name, scope) in scopes {
                let got = try await s.unreadInboxThreadCount(accounts: scope)
                let want = try await splitInboxOracle(s, accounts: scope, split: split)
                XCTAssertEqual(got, want, "split-Inbox badge, split on, seed \(seed), scope \(name)")
                let unsplit = try await oracle(s, accounts: scope)["INBOX"] ?? 0
                XCTAssertLessThan(want, unsplit + 1)   // splitting only ever hides
                if name == "both" { XCTAssertLessThan(want, unsplit, "seed \(seed): the split hid nothing, so it proves nothing") }
            }
            // The fixture must actually exercise system, Trash, Spam, category and user badges, or
            // equality above proves less than it reads as.
            XCTAssertTrue(Set(["INBOX", "TRASH", "SPAM", "DRAFT", "CATEGORY_SOCIAL", "Label_A"]).isSubset(of: sawEveryKind),
                          "seed \(seed) badged only \(sawEveryKind.sorted())")
        }
    }

    func testAnEmptyScopeBadgesNothing() async throws {
        let s = try await randomStore(seed: 7, threads: 10)
        let got = try await s.unreadThreadCounts(accounts: [])
        XCTAssertEqual(got, [:])
    }

    /// Hand-checked cases, so the rule is pinned by numbers a reader can verify, not only by the oracle.
    func testHandCheckedBadges() async throws {
        let s = try await emptyStore()
        let a = Account.migratedID, b = Self.second
        // t1: a read and an unread message, both INBOX; Label_A only on the READ one. Mixed read state
        //     counts the thread once, in every label any visible message carries.
        try await add(s, account: a, thread: "t1", message: "m1", labels: ["INBOX", "Label_A"])
        try await add(s, account: a, thread: "t1", message: "m2", labels: ["INBOX", "UNREAD"])
        try await add(s, account: a, thread: "t1", message: "m3", labels: ["INBOX", "UNREAD"])
        // t2: the only unread message is trashed. Not in INBOX's badge; in TRASH's.
        try await add(s, account: a, thread: "t2", message: "m4", labels: ["INBOX"])
        try await add(s, account: a, thread: "t2", message: "m5", labels: ["UNREAD", "TRASH"])
        // t3: STARRED only on a trashed message, unread elsewhere: no STARRED badge.
        try await add(s, account: a, thread: "t3", message: "m6", labels: ["STARRED", "TRASH"])
        try await add(s, account: a, thread: "t3", message: "m7", labels: ["UNREAD", "IMPORTANT"])
        // t4: unread spam badges Spam.
        try await add(s, account: a, thread: "t4", message: "m8", labels: ["SPAM", "UNREAD"])
        // Account b reuses t1/m1 with a different shape: unread, Label_B, no INBOX.
        try await add(s, account: b, thread: "t1", message: "m1", labels: ["Label_B", "UNREAD"])
        // ...and a read thread with INBOX that must not borrow a's unread mail.
        try await add(s, account: b, thread: "t2", message: "m2", labels: ["INBOX", "STARRED"])

        let first = try await s.unreadThreadCounts(accounts: [a])
        XCTAssertEqual(first, ["INBOX": 1, "Label_A": 1, "TRASH": 2, "IMPORTANT": 1, "SPAM": 1])
        let second = try await s.unreadThreadCounts(accounts: [b])
        XCTAssertEqual(second, ["Label_B": 1])
        let both = try await s.unreadThreadCounts(accounts: [a, b])
        XCTAssertEqual(both, ["INBOX": 1, "Label_A": 1, "TRASH": 2, "IMPORTANT": 1, "SPAM": 1, "Label_B": 1])
        let theOracle = try await oracle(s, accounts: [a, b])
        XCTAssertEqual(both, theOracle)
    }
}

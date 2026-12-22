import XCTest
@testable import MailStore

/// The label reconciliation's store write on real-sized data (2026-12-10). It replaced a refresh that
/// re-fetched every message; it must not trade that for a write that blocks the writer for minutes.
///
/// Two tests, as `PerfBudgetTests` and `LargeMailboxPerfTests` split it: a catastrophe budget in the
/// ordinary suite (20,000 messages, five seconds for every label, a hundredfold margin), and an opt-in
/// measurement at the founder's size (136,317 messages, label counts shaped like their store:
/// FARNSWORTH_PERF=1).
final class LabelReconciliationPerfTests: XCTestCase {
    private let account = "second"

    /// label -> every how-many-th message carries it, after the founder's store on 2026-12-10
    /// (CATEGORY_UPDATES 34,671 of 136k, IMPORTANT 26,833, PROMOTIONS 11,581, PERSONAL 11,010, SENT
    /// 8,644, UNREAD 8,623, CHAT 5,246, SOCIAL 2,681, INBOX a few dozen).
    private static let shape: [(label: String, every: Int)] = [
        ("CATEGORY_UPDATES", 4), ("IMPORTANT", 5), ("CATEGORY_PROMOTIONS", 12), ("CATEGORY_PERSONAL", 12),
        ("SENT", 16), ("UNREAD", 16), ("CHAT", 26), ("CATEGORY_SOCIAL", 51), ("INBOX", 3000), ("Label_1", 200),
    ]

    private func fixture(messages n: Int) async throws -> (MailStore, URL, [String: Set<String>]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("farnsworth-reconcile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try MailStore.onDisk(at: dir.appendingPathComponent("mail.sqlite"), queue: .ephemeral())
        try await store.upsertAccount(Account(id: account, email: "b@example.com", sortIndex: 1))
        try await store.upsertLabels(Self.shape.map { Label(id: $0.label, name: $0.label, type: "system", accountId: account) })
        var members: [String: Set<String>] = [:]
        var messages: [Message] = [], links: [MessageLabel] = []
        for i in 0..<n {
            messages.append(Message(id: "m\(i)", threadId: "t\(i)", internalDate: Date(timeIntervalSince1970: Double(i)),
                                    accountId: account))
            for (label, every) in Self.shape where i % every == 0 {
                links.append(MessageLabel(messageId: "m\(i)", labelId: label, accountId: account))
                members[label, default: []].insert("m\(i)")
            }
        }
        try await store.upsertThreads((0..<n).map { Thread(id: "t\($0)", accountId: account) })
        try await store.upsertMessages(messages, labels: links)
        return (store, dir, members)
    }

    /// Gmail's listing for each label: the stored members with 1% removed and as many others added,
    /// the size of change a lost history of minutes to days leaves.
    private func listings(_ members: [String: Set<String>], messages n: Int) -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        for (label, set) in members {
            var listed = set
            for (k, id) in set.sorted().enumerated() where k % 100 == 0 { listed.remove(id) }
            for k in 0..<max(1, set.count / 100) { listed.insert("m\((k * 7919 + 1) % n)") }
            out[label] = listed
        }
        return out
    }

    /// Every label applied; returns the total and the slowest label, in seconds.
    private func reconcileAll(_ store: MailStore, _ listed: [String: Set<String>], scope: Set<String>) async throws
        -> (total: TimeInterval, slowest: TimeInterval, changed: Int) {
        var slowest: TimeInterval = 0, changed = 0
        let start = Date()
        for (label, ids) in listed {
            let t = Date()
            let c = try await store.reconcileLabelMembership(labelId: label, listed: ids, scope: scope,
                                                              listedSince: Date(), accountId: account)
            changed += c.added + c.removed
            slowest = max(slowest, Date().timeIntervalSince(t))
        }
        return (Date().timeIntervalSince(start), slowest, changed)
    }

    func testReconcilingEveryLabelStaysWithinACatastropheBudget() async throws {
        let n = 20_000
        let (store, dir, members) = try await fixture(messages: n)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scope = Set((0..<n).map { "m\($0)" })
        let result = try await reconcileAll(store, listings(members, messages: n), scope: scope)
        XCTAssertGreaterThan(result.changed, 0, "the fixture must actually change something")
        XCTAssertLessThan(result.total, 5, "reconciling every label took \(result.total)s on \(n) messages: "
                          + "a catastrophe budget, not a target. Run the FARNSWORTH_PERF=1 measurement.")
    }

    /// The founder's size. Prints the numbers the findings note records.
    func testMeasureOnTheFoundersMailboxSize() async throws {
        guard ProcessInfo.processInfo.environment["FARNSWORTH_PERF"] == "1" else {
            throw XCTSkip("Set FARNSWORTH_PERF=1 to run the founder-sized measurement.")
        }
        let n = 136_317
        let (store, dir, members) = try await fixture(messages: n)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = members.values.reduce(0) { $0 + $1.count }
        let scope = Set((0..<n).map { "m\($0)" })
        let listed = listings(members, messages: n)
        let result = try await reconcileAll(store, listed, scope: scope)
        print("RECONCILE-PERF messages=\(n) labelRows=\(rows) labels=\(listed.count) changed=\(result.changed) "
              + "total=\(String(format: "%.3f", result.total))s slowestLabel=\(String(format: "%.3f", result.slowest))s")
        let again = try await reconcileAll(store, listed, scope: scope)
        print("RECONCILE-PERF nothing-to-change total=\(String(format: "%.3f", again.total))s "
              + "slowestLabel=\(String(format: "%.3f", again.slowest))s changed=\(again.changed)")
        XCTAssertEqual(again.changed, 0)
    }
}

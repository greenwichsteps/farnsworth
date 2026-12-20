import XCTest
import GRDB
import MailStore
@testable import FarnsworthUI

/// Opt-in measurement of the sync tick and of launch (overnight perf P5, from audit A2's probe).
///
/// Never runs in the normal suite. Run it with
/// `FARNSWORTH_PERF=1 swift test -c release -Xswiftc -enable-testing --package-path app/FarnsworthUI --filter IdleTickProbeTests`.
/// Prints `PERF P5` lines: statements and database time per idle tick, the time from `syncNow` to a
/// new message's row being listed, and `start()` to the first list rows.
@MainActor
final class IdleTickProbeTests: XCTestCase {
    static let messageCount = 134_000
    static let perThread = 4

    final class StatementCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        private var seconds = 0.0
        func hit(_ s: Double) { lock.lock(); n += 1; seconds += s; lock.unlock() }
        func reset() { lock.lock(); n = 0; seconds = 0; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        var dbMs: Double { lock.lock(); defer { lock.unlock() }; return seconds * 1000 }
    }

    /// A delta that writes what the test hands it, and otherwise only the cursor (what the engine did
    /// on an idle tick before P5: an unchanged history id, written anyway).
    actor ScriptedSync: MailSyncing {
        let store: MailStore
        var next: (@Sendable (MailStore) async throws -> Void)?
        init(store: MailStore) { self.store = store }
        func setNext(_ body: @escaping @Sendable (MailStore) async throws -> Void) { next = body }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
        func delta() async -> [AccountSyncFailure] {
            if let body = next { next = nil; try? await body(store) }
            try? await store.setHistoryId("1", accountId: Account.migratedID)
            return []
        }
        func reconcileLabels() async -> [AccountSyncFailure] { [] }
    }

    private func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    private func summary(_ xs: [Double]) -> String {
        let s = xs.sorted()
        return String(format: "median %8.1f  min %8.1f  max %8.1f  (n=%d)", s[s.count / 2], s.first!, s.last!, s.count)
    }

    /// Polls the main actor every millisecond until `condition` holds; returns when it first did.
    private func watch(_ condition: @escaping @MainActor () -> Bool) -> (Task<ContinuousClock.Instant?, Never>, () -> Void) {
        final class Flag: @unchecked Sendable { var stop = false }
        let flag = Flag()
        let task = Task { @MainActor () -> ContinuousClock.Instant? in
            while !flag.stop {
                if condition() { return ContinuousClock.now }
                try? await Task.sleep(for: .milliseconds(1))
            }
            return condition() ? ContinuousClock.now : nil
        }
        return (task, { flag.stop = true })
    }

    func testIdleTickAndLaunch() async throws {
        guard ProcessInfo.processInfo.environment["FARNSWORTH_PERF"] == "1" else { throw XCTSkip("opt-in: FARNSWORTH_PERF=1") }
        let counter = StatementCounter()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("p5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var config = Configuration()
        config.prepareDatabase { db in
            db.trace(options: .profile) { event in
                if case .profile(_, let d) = event { counter.hit(d) }
            }
        }
        let pool = try DatabasePool(path: dir.appendingPathComponent("m.sqlite").path, configuration: config)
        let store = try MailStore(pool)
        let primary = Account.migratedID
        try await store.upsertAccount(Account(id: "acct2", email: "two@example.com", sortIndex: 1))
        try await store.setAccountEmail(id: primary, email: "one@example.com")
        let sys = ["INBOX", "UNREAD", "STARRED", "TRASH", "SENT", "IMPORTANT", "DRAFT", "SPAM", "CATEGORY_SOCIAL"]
        for acct in [primary, "acct2"] {
            try await store.upsertLabels(sys.map { Label(id: $0, name: $0, type: "system", accountId: acct) }
                + (1...20).map { Label(id: "Label_\($0)", name: "Label \($0)", type: "user", accountId: acct) })
        }
        for (acct, total) in [(primary, Self.messageCount), ("acct2", 3_000)] {
            let threadCount = total / Self.perThread
            var made = 0
            while made < total {
                let upper = min(made + 5_000, total)
                let threads = (made..<upper).filter { $0 < threadCount }.map { Thread(id: "t\($0)", accountId: acct) }
                var messages: [Message] = []; var links: [MessageLabel] = []
                for i in made..<upper {
                    let id = "m\(i)"
                    messages.append(Message(id: id, threadId: "t\(i % threadCount)",
                                            sender: "Sender \(i % 900) <sender\(i % 900)@example.com>",
                                            subject: "Subject \(i) quarterly report",
                                            snippet: "Body text \(i) with searchable words like invoice and ledger",
                                            internalDate: Date(timeIntervalSince1970: 1_600_000_000 + Double(i) * 60),
                                            accountId: acct))
                    func l(_ x: String) { links.append(MessageLabel(messageId: id, labelId: x, accountId: acct)) }
                    if i % 10 == 0 { l("INBOX") }
                    if i % 11 == 0 { l("UNREAD") }
                    if i % 37 == 0 { l("STARRED") }
                    if i % 53 == 0 { l("TRASH") }
                    if i % 7 == 0 { l("SENT") }
                    if i % 20 == 0 { l("Label_\(i % 20 + 1)") }
                    if i % 30 == 0 { l("CATEGORY_SOCIAL") }
                }
                if !threads.isEmpty { try await store.upsertThreads(threads) }
                try await store.upsertMessages(messages)
                try await store.upsertMessageLabels(links)
                made = upper
            }
        }
        var lines: [String] = []

        // 1. start(): from entry to the first list rows, and to return. A fresh coordinator each run.
        var toList: [Double] = [], toReturn: [Double] = [], startStmts: [Double] = []
        for _ in 0..<7 {
            let c = MailboxCoordinator(store: store, scopeDefaults: .transient(), notificationDefaults: .transient())
            counter.reset()
            let (w, stop) = watch { !c.list.rows.isEmpty }
            let t0 = ContinuousClock.now
            await c.start()
            let tEnd = ContinuousClock.now
            stop()
            if let seen = await w.value { toList.append(ms(seen - t0)) }
            toReturn.append(ms(tEnd - t0)); startStmts.append(Double(counter.count))
        }
        lines.append("start() -> first list rows ms  " + summary(toList))
        lines.append("start() -> return ms           " + summary(toReturn))
        lines.append("start() statements             " + summary(startStmts))

        // 2. Idle ticks, nothing open, Inbox.
        let sync = ScriptedSync(store: store)
        let c = MailboxCoordinator(store: store, sync: sync, scopeDefaults: .transient(),
                                   notificationDefaults: .transient())
        c.markReadSetting = .manually
        await c.start()
        await c.syncNow(reconcilingLabels: false)   // warm-up: the first tick after start is a full one
        var idleStmts: [Double] = [], idleDb: [Double] = [], idleWall: [Double] = []
        for _ in 0..<9 {
            counter.reset()
            let t0 = ContinuousClock.now
            await c.syncNow(reconcilingLabels: false)
            idleWall.append(ms(ContinuousClock.now - t0)); idleStmts.append(Double(counter.count)); idleDb.append(counter.dbMs)
        }
        lines.append("idle tick statements           " + summary(idleStmts))
        lines.append("idle tick db ms                " + summary(idleDb))
        lines.append("idle tick wall ms              " + summary(idleWall))

        // 3. A tick that brings one new Inbox message: syncNow entry -> its row listed.
        var toRow: [Double] = [], tickWall: [Double] = []
        for k in 0..<7 {
            let id = "new\(k)"
            let target = MailTarget.thread(account: primary, id: "tnew\(k)")
            await sync.setNext { s in
                try await s.upsertThreads([Thread(id: "tnew\(k)", accountId: primary)])
                try await s.upsertMessages([Message(id: id, threadId: "tnew\(k)", sender: "New <n@example.com>",
                                                    subject: "New \(k)", snippet: "fresh",
                                                    internalDate: Date(timeIntervalSince1970: 1_800_000_000 + Double(k) * 60),
                                                    accountId: primary)])
                try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: "INBOX", accountId: primary),
                                                 MessageLabel(messageId: id, labelId: "UNREAD", accountId: primary)])
            }
            let (w, stop) = watch { c.list.rowsByID[target] != nil }
            let t0 = ContinuousClock.now
            await c.syncNow(reconcilingLabels: false)
            let tEnd = ContinuousClock.now
            stop()
            if let seen = await w.value { toRow.append(ms(seen - t0)) }
            tickWall.append(ms(tEnd - t0))
        }
        lines.append("new-mail tick -> row listed ms " + summary(toRow))
        lines.append("new-mail tick -> return ms     " + summary(tickWall))
        print("PERF P5\n" + lines.map { "PERF P5 " + $0 }.joined(separator: "\n"))
    }
}

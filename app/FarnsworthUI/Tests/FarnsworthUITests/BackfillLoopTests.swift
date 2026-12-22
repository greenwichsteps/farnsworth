import XCTest
@testable import FarnsworthUI
import MailStore

/// The loop that downloads older mail (progressive sync, 2026-09-25). Its sleeps are REAL but tiny:
/// an instant sleep against an empty queue spins forever, the trap `SyncScheduler`'s tests recorded.
@MainActor
final class BackfillLoopTests: XCTestCase {
    actor Script: Backfilling {
        let store: MailStore
        var results: [String: [Result<BackfillPassResult, Error>]]
        private(set) var calls: [String] = []
        var onPass: (@Sendable (String) async -> Void)?
        init(_ results: [String: [Result<BackfillPassResult, Error>]], store: MailStore) {
            self.results = results
            self.store = store
        }
        func setOnPass(_ f: @escaping @Sendable (String) async -> Void) { onPass = f }
        func pass(accountId: String,
                  onProgress: @escaping @Sendable (Int, Int) -> Void) async throws -> BackfillPassResult {
            calls.append(accountId)
            await onPass?(accountId)
            onProgress(5, 10)
            // Let the progress tick's main-actor hop land before the pass returns and the loop clears
            // progress. The hop is already queued on the main actor, which runs its jobs in order, so a
            // turn there after it is enough; a 20 ms sleep here was a guess that a slow runner could lose.
            await MainActor.run {}
            var queue = results[accountId] ?? []
            let next = queue.isEmpty ? Result<BackfillPassResult, Error>.success(.incomplete(fetched: 0))
                                     : queue.removeFirst()
            results[accountId] = queue
            let outcome = try next.get()
            // A REAL pass stamps completion; mirrored here rather than faked, so a test relying on
            // `accountsNeedingBackfill()` seeing the account drop out is actually exercising that.
            if case .complete = outcome {
                try? await store.setBackfillCompleted(accountId: accountId, at: Date())
            }
            return outcome
        }
    }
    struct Boom: Error {}

    actor Sleeps { private(set) var all: [Duration] = []; func add(_ d: Duration) { all.append(d) } }

    private func store(_ ids: [String]) async throws -> MailStore {
        let s = try MailStore()
        for (i, id) in ids.enumerated() {
            try await s.upsertAccount(Account(id: id, email: "\(id)@x.com", sortIndex: i))
            try await s.setHistoryId("1", accountId: id)
        }
        return s
    }

    /// Runs the loop until `until` holds (10 s deadline; returns as soon as it holds), then cancels it.
    private func run(_ loop: BackfillLoop, until: @escaping () async -> Bool) async {
        let task = Task { await loop.run() }
        let deadline = Date().addingTimeInterval(10)
        while await !until() && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        _ = await task.value
    }

    private func loop(_ s: MailStore, _ b: Script, _ sleeps: Sleeps,
                      progress: @escaping @MainActor (String, BackfillProgress?) -> Void = { _, _ in }) -> BackfillLoop {
        BackfillLoop(store: s, backfill: b,
                     sleep: { d in await sleeps.add(d); try? await Task.sleep(for: .milliseconds(1)) },
                     onProgress: progress)
    }

    func testItRunsPassesUntilCompleteThenMovesToTheNextAccount() async throws {
        let s = try await store([Account.migratedID, "second"])
        let b = Script([Account.migratedID: [.success(.complete)],
                        "second": [.success(.incomplete(fetched: 3)), .success(.complete)]], store: s)
        let sleeps = Sleeps()
        let l = loop(s, b, sleeps)
        await run(l) { await b.calls.count >= 3 }
        let calls = await b.calls
        XCTAssertEqual(Array(calls.prefix(3)), [Account.migratedID, "second", "second"])
        // Review Finding 1's regression guard: a completed account is not re-picked while nothing
        // has reopened it.
        XCTAssertEqual(calls.filter { $0 == Account.migratedID }.count, 1,
                       "a completed backfill was retried although nothing reopened it")
    }

    func testAThrownPassBacksOffDoubling() async throws {
        let s = try await store(["second"])
        let b = Script(["second": [.failure(Boom()), .failure(Boom()), .failure(Boom())]], store: s)
        let sleeps = Sleeps()
        await run(loop(s, b, sleeps)) { await b.calls.count >= 3 }
        let slept = await sleeps.all
        XCTAssertEqual(Array(slept.prefix(2)), [.seconds(60), .seconds(120)])
    }

    /// Review Finding 2: one account's persistently failing pass -- an expired or revoked token, the
    /// 7-day expiry the spec names -- must not starve every account behind it.
    func testAFailingAccountDoesNotBlockTheNextOne() async throws {
        let s = try await store(["A", "B"])   // sortIndex order: A first, B second
        let b = Script(["A": [.failure(Boom()), .failure(Boom()), .failure(Boom())],
                        "B": [.success(.complete)]], store: s)
        let sleeps = Sleeps()
        actor SleepCountBeforeB {
            private(set) var value: Int?
            func record(_ v: Int) { if value == nil { value = v } }
        }
        let beforeB = SleepCountBeforeB()
        await b.setOnPass { id in
            if id == "B" {
                let count = await sleeps.all.count
                await beforeB.record(count)
            }
        }
        await run(loop(s, b, sleeps)) { await b.calls.count >= 2 }
        let calls = await b.calls
        XCTAssertEqual(Array(calls.prefix(2)), ["A", "B"], "A's failure blocked B from being tried at all")
        let sleepCountBeforeB = await beforeB.value
        XCTAssertEqual(sleepCountBeforeB, 0, "a failing account must not block the next one behind a sleep")
    }

    /// Review Focus 3: an id Gmail never serves must not loop forever.
    func testAnAccountThatNeverProgressesIsSkippedAfterTheStallLimit() async throws {
        let s = try await store(["second"])
        let b = Script([:], store: s)   // every pass: .incomplete(fetched: 0)
        let sleeps = Sleeps()
        await run(loop(s, b, sleeps)) { await sleeps.all.count >= 6 }
        let calls = await b.calls
        XCTAssertEqual(calls.count, BackfillLoop.stallLimit, "the loop kept retrying an account making no progress")
    }

    /// Review L3 (2026-11-11): a pass Gmail refused chunks in made no progress for a reason that
    /// passes (throttling), so it never counts toward the stall limit.
    func testRefusedPassesAreNotStalls() async throws {
        let s = try await store(["second"])
        let refused = Array(repeating: Result<BackfillPassResult, Error>.success(.incomplete(fetched: 0, refused: 1)),
                            count: BackfillLoop.stallLimit + 2)
        let b = Script(["second": refused], store: s)
        let sleeps = Sleeps()
        await run(loop(s, b, sleeps)) { await b.calls.count >= BackfillLoop.stallLimit + 2 }
        let calls = await b.calls
        XCTAssertGreaterThan(calls.count, BackfillLoop.stallLimit, "a throttled account was parked as stalled")
    }

    /// After Reset Local Copy (review, 2026-09-30): a stalled account is picked up again at once,
    /// not after the next launch, because its re-download starts from nothing.
    func testForgettingAStalledAccountLetsItsBackfillRunAgain() async throws {
        let s = try await store(["second"])
        let b = Script([:], store: s)   // every pass: .incomplete(fetched: 0)
        let sleeps = Sleeps()
        let l = loop(s, b, sleeps)
        let task = Task { await l.run() }
        let deadline = Date().addingTimeInterval(10)
        while await b.calls.count < BackfillLoop.stallLimit, Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        // Stalled now: idle sleeps pile up, no new passes.
        while await sleeps.all.count < 6, Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        let stalledAt = await b.calls.count
        XCTAssertEqual(stalledAt, BackfillLoop.stallLimit)

        l.forget("second")
        while await b.calls.count == stalledAt, Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        _ = await task.value

        let after = await b.calls.count
        XCTAssertGreaterThan(after, stalledAt, "a forgotten account stayed stalled until relaunch")
    }

    /// Review Finding 1: something (a later delta finding more ids, or the `historyTooOld`
    /// fallback) can clear `backfillCompletedAt` again after a pass has already completed. The loop
    /// must pick the account back up rather than having remembered it as permanently done.
    ///
    /// Deliberately ONE continuous `run()` across the reopening (not two separate `loop(...)`
    /// instances): the defect this guards is in-memory state surviving only for as long as the SAME
    /// loop keeps running, so restarting the loop would recover on its own and prove nothing.
    func testAnAccountWhoseBackfillIsOwedAgainIsPickedBackUp() async throws {
        let s = try await store(["second"])
        let b = Script(["second": [.success(.complete)]], store: s)
        let sleeps = Sleeps()
        let l = loop(s, b, sleeps)
        let task = Task { await l.run() }
        // Wait for the completion STAMP to actually land, not merely for the call to have started:
        // `Script` decides the outcome and stamps AFTER its own internal delay, so waiting on `calls`
        // alone would race the stamp -- clearing it too early would just be overwritten a moment
        // later by the in-flight pass's own `at: Date()` write.
        var needing = try await s.accountsNeedingBackfill()
        let firstDeadline = Date().addingTimeInterval(10)
        while !needing.isEmpty && Date() < firstDeadline {
            try? await Task.sleep(for: .milliseconds(1))
            needing = try await s.accountsNeedingBackfill()
        }
        XCTAssertTrue(needing.isEmpty, "the first pass's completion stamp never landed")
        let firstRoundCalls = await b.calls.count
        XCTAssertEqual(firstRoundCalls, 1)
        // Something reopens the backfill while the SAME loop is still running -- a later delta
        // finding more ids, or the `historyTooOld` fallback -- with no app restart involved.
        try await s.setBackfillCompleted(accountId: "second", at: nil)
        let secondDeadline = Date().addingTimeInterval(10)
        while await b.calls.count < 2 && Date() < secondDeadline { try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        _ = await task.value
        let secondRoundCalls = await b.calls.count
        XCTAssertEqual(secondRoundCalls, 2, "an account whose backfill is owed again was not picked back up")
    }

    /// Review Focus 2.
    func testARemovedAccountIsNotRetried() async throws {
        let s = try await store([Account.migratedID, "second"])
        let b = Script(["second": [.failure(Boom())]], store: s)
        await b.setOnPass { id in if id == "second" { try? await s.removeAccount(id: "second") } }
        let sleeps = Sleeps()
        await run(loop(s, b, sleeps)) { await sleeps.all.count >= 4 }
        let secondCalls = await b.calls.filter { $0 == "second" }.count
        XCTAssertEqual(secondCalls, 1)
    }

    func testProgressIsReportedAndClearedWhenAnAccountCompletes() async throws {
        let s = try await store(["second"])
        let b = Script(["second": [.success(.complete)]], store: s)
        var seen: [BackfillProgress?] = []
        let sleeps = Sleeps()
        await run(loop(s, b, sleeps, progress: { _, p in seen.append(p) })) {
            await b.calls.count >= 1 && seen.last.flatMap { $0 } == nil && seen.count >= 3
        }
        // Announced before the pass lists anything (2026-11-10), then counted, then cleared.
        XCTAssertEqual(seen.first ?? nil, BackfillProgress(done: 0, total: 0))
        XCTAssertTrue(seen.contains(BackfillProgress(done: 5, total: 10)))
        XCTAssertEqual(seen.last ?? BackfillProgress(done: -1, total: -1), nil)
    }

    /// A pass that re-checks stored mail after Gmail lost the history says so (founder, 2026-12-10:
    /// "Updating mail"): announced as updating when the store has the refresh requested, and counted as
    /// updating while the pass says it is.
    actor UpdatingScript: Backfilling {
        let store: MailStore
        init(store: MailStore) { self.store = store }
        func pass(accountId: String, onProgress: @escaping @Sendable (Int, Int) -> Void) async throws -> BackfillPassResult {
            XCTFail("the loop must call the pass that reports updating"); return .complete
        }
        func pass(accountId: String, onProgress: @escaping @Sendable (Int, Int) -> Void,
                  onUpdating: @escaping @Sendable (Bool) -> Void) async throws -> BackfillPassResult {
            onUpdating(true)
            onProgress(3, 6)
            await MainActor.run {}   // the tick's hop is queued ahead of this turn (see Script)
            onUpdating(false)
            onProgress(6, 6)
            await MainActor.run {}
            try? await store.setBackfillCompleted(accountId: accountId, at: Date())
            return .complete
        }
    }

    func testARefreshingAccountIsAnnouncedAndCountedAsUpdating() async throws {
        let s = try await store(["second"])
        try await s.requestBackfillRefresh(accountId: "second")
        let b = UpdatingScript(store: s)
        var seen: [BackfillProgress?] = []
        let l = BackfillLoop(store: s, backfill: b, sleep: { _ in try? await Task.sleep(for: .milliseconds(1)) },
                             onProgress: { _, p in seen.append(p) })
        await run(l) { seen.count >= 4 && seen.last.flatMap { $0 } == nil }
        XCTAssertEqual(seen.first ?? nil, BackfillProgress(done: 0, total: 0, updating: true))
        XCTAssertTrue(seen.contains(BackfillProgress(done: 3, total: 6, updating: true)))
        XCTAssertTrue(seen.contains(BackfillProgress(done: 6, total: 6, updating: false)))
    }
}

import XCTest
@testable import FarnsworthUI
import MailStore

@MainActor
final class SessionModelTests: XCTestCase {
    struct TestError: Error {}

    /// Models the bug found in the 2026-09-09 live-verify: the user closes the consent tab, so the
    /// loopback listener never receives a request and `signInInteractively` never returns on its own.
    ///
    /// On cancel it throws its OWN error type, not `CancellationError` — matching production, where
    /// `GoogleOAuth` resolves a cancelled wait with `OAuthError.canceled`. A bare `Task.sleep` fake
    /// throws `CancellationError` instead, and that infidelity is exactly what let a real bug ship:
    /// the code matched on `CancellationError`, the fake obliged, and the suite went green while
    /// Cancel actually landed the user on the `.failed` error card.
    actor HangingAuth: Authenticating {
        struct Canceled: Error {}
        private var cont: CheckedContinuation<Void, Error>?
        private var didCancel = false
        func hasSilentCredentials(accountID: String) async -> Bool { false }
        func signInInteractively(services: Set<GoogleService>) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    Task { await self.store(c) }
                }
            } onCancel: { Task { await self.fireCanceled() } }
        }
        // A real flag, not `Task.isCancelled`: `store` runs inside an unstructured `Task {}`, which does
        // NOT inherit cancellation, so that check was dead and a cancel arriving first would leak the
        // continuation.
        private func store(_ c: CheckedContinuation<Void, Error>) {
            if didCancel { c.resume(throwing: Canceled()) } else { cont = c }
        }
        private func fireCanceled() {
            didCancel = true
            let c = cont; cont = nil; c?.resume(throwing: Canceled())
        }
    }

    /// Wait until `predicate` holds, bounded by a real deadline so a genuine failure fails fast rather
    /// than hanging the suite. Deliberately a short `sleep` rather than `Task.yield()`: yielding does not
    /// guarantee the other task progresses, so a yield-counted loop is flaky under load.
    private func waitFor(_ predicate: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !predicate() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// The async overload: `predicate` itself needs to hop actors (e.g. reading an actor-isolated
    /// counter), which the synchronous form above cannot express.
    private func waitFor(_ predicate: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while await !predicate() && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
    }

    /// Records that a task ran to completion, so a test can await the REAL unwind with a deadline.
    actor Done { private(set) var isSet = false; func set() { isSet = true } }

    /// Bounded wait for the sign-in task to actually finish. Both weaker forms have already bitten:
    /// asserting only on the synchronous `phase` write was a false negative (the whole test passed with
    /// `signInTask?.cancel()` deleted), and an unbounded `await task.value` HANGS the suite when cancel
    /// does not work instead of failing it.
    private func waitForCompletion(_ done: Done) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await done.isSet { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    /// **`signedIn` is a SET, not a Bool** (GRE-205): the same question `LiveAuth` now answers per
    /// account, so a fake exercising two accounts can tell "nobody" from "the OTHER one".
    /// `signInInteractively` marks `Account.migratedID` signed in, matching every existing test, which
    /// only ever signs in the one account the app starts with.
    actor FakeAuth: Authenticating {
        private var signedIn: Set<String>
        private let failSignIn: Bool
        private(set) var signInCalls = 0
        init(signedIn: Set<String> = [], failSignIn: Bool = false) {
            self.signedIn = signedIn; self.failSignIn = failSignIn
        }
        func hasSilentCredentials(accountID: String) async -> Bool { signedIn.contains(accountID) }
        /// An account signed in outside the session: Settings > Accounts, +.
        func addedInSettings(_ id: String) { signedIn.insert(id) }
        func signInInteractively(services: Set<GoogleService>) async throws {
            signInCalls += 1
            if failSignIn { throw TestError() }
            signedIn.insert(Account.migratedID)
        }
    }
    /// `fullSyncAccounts` records the accounts list each call received, in order, so a test can pin
    /// WHICH accounts were full-synced rather than only how many times. `fulls` is the old count, kept
    /// so the tests that only cared about the count did not have to change shape. `failFull: true`
    /// fails EVERY account passed in a given call (GRE-205 fix round 1: `fullSync` no longer throws,
    /// it returns which accounts failed, mirroring `delta()`/`reconcileLabels()`).
    actor FakeSync: MailSyncing {
        private let failFull: Bool
        private(set) var fullSyncAccounts: [[String]] = []
        private(set) var deltas = 0
        init(failFull: Bool = false) { self.failFull = failFull }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] {
            fullSyncAccounts.append(accounts)
            guard failFull else { return [] }
            return accounts.map { AccountSyncFailure(accountId: $0, email: nil, message: "test failure") }
        }
        var fulls: Int { fullSyncAccounts.count }
        func delta() async -> [AccountSyncFailure] { deltas += 1 ; return [] }
        private(set) var labelReconciles = 0
        func reconcileLabels() async -> [AccountSyncFailure] { labelReconciles += 1 ; return [] }
        func labelCount() -> Int { labelReconciles }
    }

    private func emptyStore() throws -> MailStore { try MailStore() }
    private func syncedStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.setSyncState(SyncState(historyId: "100"))
        return s
    }

    func testNoCredentialsSignedOut() async throws {
        let m = SessionModel(store: try emptyStore(), auth: FakeAuth(signedIn: []),
                             sync: FakeSync(), flush: NoFlush())
        await m.start()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut, got \(m.phase)") }
    }

    func testSignInEmptyStoreFullSyncsThenReady() async throws {
        let sync = FakeSync()
        let m = SessionModel(store: try emptyStore(), auth: FakeAuth(signedIn: []),
                             sync: sync, flush: NoFlush())
        await m.start()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut") }
        await m.signIn(services: Set(GoogleService.allCases))
        guard case .ready = m.phase else { return XCTFail("expected ready, got \(m.phase)") }
        let fulls = await sync.fulls
        XCTAssertEqual(fulls, 1)   // empty store -> full sync ran
    }

    /// Review 3-compose-send #5: a reopened mailbox window builds a second session on the SAME store
    /// while the first one's coordinator may still be inside `drafts.send` for a row it claimed. The
    /// crash recovery that puts 'sending' rows back to 'queued' must run once per process, or the new
    /// session's flush claims that row again and sends it a second time.
    func testASecondSessionDoesNotResetARowAnotherIsSending() async throws {
        let store = try await syncedStore()
        try await store.insertOutbox(OutboxEntry(id: "o1", draftId: "d1", threadId: nil, toSummary: "a@b.com",
                                                 subject: "Hi", status: "queued", attempts: 0, lastError: nil,
                                                 createdAt: Date()))
        let first = SessionModel(store: store, auth: FakeAuth(signedIn: [Account.migratedID]),
                                 sync: FakeSync(), flush: NoFlush())
        await first.start()
        // The first session's flush claims the row and is waiting on Gmail.
        let claimed = try await store.claimOutboxForSending(id: "o1")
        XCTAssertTrue(claimed)
        let second = SessionModel(store: store, auth: FakeAuth(signedIn: [Account.migratedID]),
                                  sync: FakeSync(), flush: NoFlush())
        await second.start()
        let row = try await store.outboxEntries().first { $0.id == "o1" }
        XCTAssertEqual(row?.status, "sending", "a reopened window put an in-flight send back in the queue")
    }

    func testAlreadySyncedReadyWithoutFullSyncAndBackgroundDelta() async throws {
        let sync = FakeSync()
        let m = SessionModel(store: try await syncedStore(), auth: FakeAuth(signedIn: [Account.migratedID]),
                             sync: sync, flush: NoFlush())
        await m.start()
        guard case .ready = m.phase else { return XCTFail("expected ready, got \(m.phase)") }
        let fullsAfterReady = await sync.fulls
        XCTAssertEqual(fullsAfterReady, 0)   // already synced -> no full sync
        // the delta is fire-and-forget; poll the actor's counter (deterministic, no sleep-race)
        var ran = false
        for _ in 0..<1000 where !ran {
            if await sync.deltas >= 1 { ran = true } else { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertTrue(ran, "background delta should have run")
    }

    func testSignInFailureFailed() async throws {
        let m = SessionModel(store: try emptyStore(), auth: FakeAuth(signedIn: [], failSignIn: true),
                             sync: FakeSync(), flush: NoFlush())
        await m.start()
        await m.signIn(services: Set(GoogleService.allCases))
        guard case .failed = m.phase else { return XCTFail("expected failed, got \(m.phase)") }
    }

    func testSyncFailureFailed() async throws {
        let m = SessionModel(store: try emptyStore(), auth: FakeAuth(signedIn: [Account.migratedID]),
                             sync: FakeSync(failFull: true), flush: NoFlush())
        await m.start()
        guard case .failed = m.phase else { return XCTFail("expected failed, got \(m.phase)") }
    }

    // MARK: - GRE-270 onboarding robustness

    /// A sync that fails a fixed number of times, then succeeds — for exercising retry-from-.failed.
    actor FlakySync: MailSyncing {
        private var failsRemaining: Int
        init(failFirst: Int) { self.failsRemaining = failFirst }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] {
            guard failsRemaining > 0 else { return [] }
            failsRemaining -= 1
            return accounts.map { AccountSyncFailure(accountId: $0, email: nil, message: "flaky") }
        }
        func delta() async -> [AccountSyncFailure] { [] }
        func reconcileLabels() async -> [AccountSyncFailure] { [] }
    }

    func testRetryFromSignInFailureReturnsToSignedOut() async throws {
        let m = SessionModel(store: try emptyStore(), auth: FakeAuth(signedIn: [], failSignIn: true),
                             sync: FakeSync(), flush: NoFlush())
        await m.start(); await m.signIn(services: Set(GoogleService.allCases))
        guard case .failed = m.phase else { return XCTFail("expected failed") }
        await m.retry()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut after retry, got \(m.phase)") }
    }

    func testRetryAfterTransientSyncFailureReachesReady() async throws {
        let m = SessionModel(store: try emptyStore(), auth: FakeAuth(signedIn: [Account.migratedID]),
                             sync: FlakySync(failFirst: 1), flush: NoFlush())
        await m.start()
        guard case .failed = m.phase else { return XCTFail("expected failed on first sync") }
        await m.retry()
        guard case .ready = m.phase else { return XCTFail("expected ready after retry, got \(m.phase)") }
    }

    func testConcurrentStartRunsFullSyncOnce() async throws {
        // Two overlapping start() calls (e.g. SwiftUI re-invoking .task) must not both drive enterData.
        let sync = FakeSync()
        let m = SessionModel(store: try emptyStore(), auth: FakeAuth(signedIn: [Account.migratedID]), sync: sync, flush: NoFlush())
        async let a: Void = m.start()
        async let b: Void = m.start()
        _ = await (a, b)
        let fulls = await sync.fulls
        XCTAssertEqual(fulls, 1, "a re-entrant start must not run a second full sync")
    }
    func testCancelSignInReturnsToOnboarding() async throws {
        // Closing the consent tab sends NOTHING back, so the sign-in never completes by itself. The
        // user must be able to get out; before this, `.signingIn` was a naked spinner with no exit and
        // force-quit was the only escape.
        let m = SessionModel(store: try emptyStore(), auth: HangingAuth(), sync: FakeSync(), flush: NoFlush())
        await m.start()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut") }

        let done = Done()
        let signing = Task { await m.signIn(services: Set(GoogleService.allCases)); await done.set() }
        await waitFor { if case .signingIn = m.phase { return true }; return false }

        m.cancelSignIn()
        let finished = await waitForCompletion(done)
        signing.cancel()
        XCTAssertTrue(finished, "cancel did not unwind the sign-in within 2s")

        guard case .signedOut = m.phase else {
            return XCTFail("cancel must return to onboarding, not strand or error; got \(m.phase)")
        }
    }

    func testCancelledSignInIsNotShownAsAnError() async throws {
        // A user-initiated cancel is not a failure: it must NOT land on the `.failed` error card.
        let m = SessionModel(store: try emptyStore(), auth: HangingAuth(), sync: FakeSync(), flush: NoFlush())
        await m.start()
        let done = Done()
        let signing = Task { await m.signIn(services: Set(GoogleService.allCases)); await done.set() }
        await waitFor { if case .signingIn = m.phase { return true }; return false }

        m.cancelSignIn()
        let finished = await waitForCompletion(done)   // the clobber, if any, lands here
        signing.cancel()
        XCTAssertTrue(finished, "cancel did not unwind the sign-in within 2s")

        if case .failed(let msg) = m.phase { XCTFail("cancel surfaced as an error card: \(msg)") }
    }

    /// GRE-485: launch is one of the two paths that list labels, and nothing asserted it. The double
    /// grew a `labelCount()` that no test called, so flipping `SessionModel`'s `reconcilingLabels` to
    /// false left the whole suite green (review M5).
    func testLaunchReconcilesLabels() async throws {
        let sync = FakeSync()
        let m = SessionModel(store: try await syncedStore(), auth: FakeAuth(signedIn: [Account.migratedID]),
                             sync: sync, flush: NoFlush())

        await m.start()
        // The launch delta is fire-and-forget, so let it run.
        for _ in 0..<1000 where await sync.labelCount() == 0 { try? await Task.sleep(for: .milliseconds(10)) }

        let labels = await sync.labelCount()
        XCTAssertEqual(labels, 1, "launch did not list labels, so a label made in Gmail stayed invisible")
    }

    // MARK: - GRE-205 task 6: first-run becomes per-account (the wedge)

    /// THE WEDGE (spec section 5). `sync_state.accountId` cascades from `account`, and first-run was
    /// decided by `syncState()` defaulted to `Account.migratedID`. Deleting that account therefore
    /// flipped a healthy multi-account install back into "first run" and full-synced against a row
    /// that no longer existed: a permanent "Sync failed" card beside a perfectly good second account.
    func testRemovingTheMigratedAccountDoesNotSendTheAppIntoAFailingFullSync() async throws {
        let store = try MailStore()
        for id in [Account.migratedID, "second"] {
            try await store.upsertAccount(Account(id: id, email: "\(id)@x.com", sortIndex: 0))
            try await store.setSyncState(SyncState(historyId: "100", accountId: id))
        }
        try await store.removeAccount(id: Account.migratedID)

        let sync = FakeSync()
        let m = SessionModel(store: store, auth: FakeAuth(signedIn: ["second"]), sync: sync, flush: NoFlush())
        await m.start()

        guard case .ready = m.phase else { return XCTFail("expected ready, got \(m.phase)") }
        let fulls = await sync.fullSyncAccounts
        XCTAssertEqual(fulls, [], "it full-synced an account that has a cursor, or one that is deleted")
    }

    /// The other direction, and CHANGED by progressive sync (2026-09-25): an account with no cursor
    /// used to be full-synced directly at launch, blocking whatever else was ready behind it. Now the
    /// splash blocks only when NO account can show mail yet (see the guard in `enterData`), so with
    /// the migrated account already synced, "fresh" having no cursor must not run a blocking sync at
    /// all -- it gets its Phase 1 from the launch's background delta instead, which
    /// `testLaunchWithOneSyncedAccountAndOneUnsyncedOpensTheMailbox` below pins.
    func testOnlyTheAccountsWithoutACursorAreFullSynced() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "a@x.com", sortIndex: 0))
        try await store.setSyncState(SyncState(historyId: "100", accountId: Account.migratedID))
        try await store.upsertAccount(Account(id: "fresh", email: "b@x.com", sortIndex: 1))

        let sync = FakeSync()
        let m = SessionModel(store: store, auth: FakeAuth(signedIn: [Account.migratedID]), sync: sync, flush: NoFlush())
        await m.start()

        guard case .ready = m.phase else { return XCTFail("expected ready, got \(m.phase)") }
        let fulls = await sync.fullSyncAccounts
        XCTAssertEqual(fulls, [], "the unsynced account must not block the synced one behind its own full sync")
    }

    func testSignedOutOnlyWhenNoAccountHasCredentials() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "a@x.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "second", email: "b@x.com", sortIndex: 1))
        try await store.setSyncState(SyncState(historyId: "1", accountId: "second"))

        // Only the SECOND account is signed in. A check pinned to the migrated account says signedOut.
        let m = SessionModel(store: store, auth: FakeAuth(signedIn: ["second"]), sync: FakeSync(), flush: NoFlush())
        await m.start()
        guard case .ready = m.phase else { return XCTFail("expected ready, got \(m.phase)") }
    }

    /// Progressive sync (2026-09-25, founder live check): adding a 134,003-message account and
    /// relaunching put the whole app on the syncing splash for hours, because any account without a
    /// cursor was treated as first run. One synced account is enough to open the mailbox; the other
    /// gets its Phase 1 from the launch sync, in the background.
    func testLaunchWithOneSyncedAccountAndOneUnsyncedOpensTheMailbox() async throws {
        let store = try await syncedStore()   // the migrated account, with a cursor
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        let sync = FakeSync()
        let m = SessionModel(store: store, auth: FakeAuth(signedIn: [Account.migratedID, "second"]),
                             sync: sync, flush: NoFlush())
        await m.start()
        guard case .ready = m.phase else { return XCTFail("expected ready, got \(m.phase)") }
        let firstSyncs = await sync.fulls
        XCTAssertEqual(firstSyncs, 0, "launch blocked on the unsynced account's first sync")
        await waitFor { await sync.deltas > 0 }
        let deltas = await sync.deltas
        XCTAssertGreaterThan(deltas, 0, "nothing gave the unsynced account its Phase 1")
    }

    // MARK: - GRE-205 fix round 1: a first-run sync can itself be partial

    /// `FakeSync`'s single `failFull` flag fails or passes EVERY account in a call, so it cannot
    /// represent "one account worked, one did not" at all. This double can: it writes a real thread
    /// and message into the store for every account NOT in `failing` (mimicking a real successful
    /// ingest), so a test can prove mail is actually REACHABLE afterward, not merely that the method
    /// returned without an error.
    actor PartialFullSync: MailSyncing {
        private let store: MailStore
        private let failing: Set<String>
        init(store: MailStore, failing: Set<String>) { self.store = store; self.failing = failing }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] {
            var failures: [AccountSyncFailure] = []
            for accountId in accounts {
                if failing.contains(accountId) {
                    failures.append(AccountSyncFailure(accountId: accountId, email: nil, message: "sync failed"))
                } else {
                    try? await store.upsertThreads([Thread(id: "\(accountId)-t1", accountId: accountId)])
                    try? await store.upsertMessages([Message(id: "\(accountId)-m1", threadId: "\(accountId)-t1",
                                                              accountId: accountId)])
                }
            }
            return failures
        }
        // Progressive sync (2026-09-25) made the launch's `syncNow()` unconditional, so it now runs
        // even after a first sync that only PARTLY succeeded, and `deltaFailures` is assigned
        // wholesale from whatever this returns (`MailboxCoordinator.syncNow`'s "record AND clear").
        // A stub returning `[]` here raced that background call against the test's own assertion:
        // whichever finished first decided whether `coordinator.syncFailures` still named "second",
        // flaky in practice (roughly one run in three). A real retry would hit the SAME failure for
        // an account whose problem has not changed, so report it here too, deterministically.
        //
        // Review finding (fix round 1): a faithful `delta()` is not enough on its own. Without
        // holding it open, the assertion below could be satisfied by EITHER the coordinator's
        // `initialSyncFailures` seed OR this racing delta -- so it would keep passing even if the
        // seed were removed, whenever the delta happened to land first. Gated the same way
        // `GatedFullSync` above holds `initialSync`, so a test can assert while the seed is
        // PROVABLY the only possible source, then release and assert again.
        private var deltaContinuation: CheckedContinuation<Void, Never>?
        private var deltaReleased = false
        private(set) var deltaCalls = 0
        func releaseDelta() {
            deltaReleased = true
            let c = deltaContinuation; deltaContinuation = nil; c?.resume()
        }
        func delta() async -> [AccountSyncFailure] {
            if !deltaReleased {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in deltaContinuation = c }
            }
            deltaCalls += 1
            return failing.map { AccountSyncFailure(accountId: $0, email: nil, message: "sync failed") }
        }
        func reconcileLabels() async -> [AccountSyncFailure] { [] }
    }

    /// Review finding (GRE-205, fix round 1): with two accounts both missing a cursor, one account
    /// failing must not hide the OTHER account's mail behind a permanent "Sync failed" card. Before
    /// this fix, `LiveSync.fullSync` aborted on the first failure and `enterData` returned out of its
    /// catch before a coordinator was ever built, so the healthy account's mail sat in the store with
    /// no UI able to reach it.
    ///
    /// **The launch delta is held open for the first assertion** (review finding, fix round 1): with
    /// `PartialFullSync.delta()` free to run, it would report the same failure `initialSyncFailures`
    /// does, so the assertion could pass even with the seed deleted -- it would just be reading a
    /// racing delta instead. Holding it makes the seed PROVABLY the only source available yet. The
    /// second assertion, after releasing, pins that the faithful retry keeps reporting it rather than
    /// silently clearing it once a real delta round-trips.
    func testOneAccountFailingDoesNotHideTheOtherAccountsMail() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "a@x.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "second", email: "b@x.com", sortIndex: 1))
        let sync = PartialFullSync(store: store, failing: ["second"])

        let m = SessionModel(store: store, auth: FakeAuth(signedIn: [Account.migratedID, "second"]),
                             sync: sync, flush: NoFlush())
        await m.start()

        guard case .ready(let coordinator) = m.phase else { return XCTFail("expected ready, got \(m.phase)") }
        let healthyIDs = try await store.allMessageIDs(accountId: Account.migratedID)
        XCTAssertEqual(healthyIDs, ["primary-m1"],
                       "the healthy account's mail must be reachable through the store, not merely synced")
        // The launch's background delta is still held inside `sync.delta()` here, so this can ONLY
        // be `MailboxCoordinator`'s `initialSyncFailures` seed.
        XCTAssertEqual(coordinator.syncFailures.map(\.accountId), ["second"],
                       "the failing account must be recorded, not swallowed")

        // Release the held delta and let it land, then confirm the faithful retry still reports the
        // same failure rather than clearing it out from under the seed.
        await sync.releaseDelta()
        await waitFor { await sync.deltaCalls >= 1 }
        let landed = await sync.deltaCalls
        XCTAssertGreaterThanOrEqual(landed, 1, "the held delta never landed")
        XCTAssertEqual(coordinator.syncFailures.map(\.accountId), ["second"],
                       "a faithful retry must keep reporting the persisting failure, not clear it")
    }

    /// The other direction, so fix 2 above cannot quietly turn every failure into a silent success:
    /// when NOTHING synced, the session must still land on `.failed`.
    func testWhenEveryAccountFailsTheSessionStillLandsOnFailed() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "a@x.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "second", email: "b@x.com", sortIndex: 1))
        let sync = PartialFullSync(store: store, failing: [Account.migratedID, "second"])

        let m = SessionModel(store: store, auth: FakeAuth(signedIn: [Account.migratedID, "second"]),
                             sync: sync, flush: NoFlush())
        await m.start()

        guard case .failed = m.phase else { return XCTFail("expected failed, got \(m.phase)") }
    }

    // MARK: - GRE-205 task 8: the Accounts pane's sign-out wire

    /// The whole point of `accountsChanged()`: removing the last account must return the window to
    /// onboarding, or the app sits on a mailbox with nobody signed in and no route back.
    func testAccountsChangedReturnsToSignedOutWhenTheLastAccountIsRemoved() async throws {
        let store = try await syncedStore()
        let m = SessionModel(store: store, auth: FakeAuth(signedIn: [Account.migratedID]),
                             sync: FakeSync(), flush: NoFlush())
        await m.start()
        guard case .ready = m.phase else { return XCTFail("expected ready, got \(m.phase)") }

        try await store.removeAccount(id: Account.migratedID)
        await m.accountsChanged()

        guard case .signedOut = m.phase else {
            return XCTFail("expected signedOut once every account was removed, got \(m.phase)")
        }
    }

    /// The other direction: a second account being removed must NOT sign the whole session out while
    /// the first one is still signed in.
    func testAccountsChangedStaysReadyWhenAnAccountRemains() async throws {
        let store = try await syncedStore()
        try await store.upsertAccount(Account(id: "second", email: "second@x.com", sortIndex: 1))
        try await store.setSyncState(SyncState(historyId: "1", accountId: "second"))
        let m = SessionModel(store: store, auth: FakeAuth(signedIn: [Account.migratedID, "second"]),
                             sync: FakeSync(), flush: NoFlush())
        await m.start()
        guard case .ready = m.phase else { return XCTFail("expected ready, got \(m.phase)") }

        try await store.removeAccount(id: "second")
        await m.accountsChanged()

        guard case .ready = m.phase else {
            return XCTFail("removing ONE of two accounts must not sign the session out, got \(m.phase)")
        }
    }

    /// `accountsChanged()` only re-evaluates from `.ready` (see its own doc comment): calling it while
    /// signed out must not crash or otherwise misbehave, since the Accounts pane can theoretically
    /// still be open across a sign-out.
    func testAccountsChangedDoesNothingWhenNotReady() async throws {
        let m = SessionModel(store: try emptyStore(), auth: FakeAuth(signedIn: []),
                             sync: FakeSync(), flush: NoFlush())
        await m.start()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut") }
        await m.accountsChanged()
        guard case .signedOut = m.phase else { return XCTFail("expected to stay signedOut, got \(m.phase)") }
    }

    /// Review 2026-12-18, accounts #2: remove the only account and add one in the same Settings pane. The
    /// window behind it went on asking how to sign in, and nothing synced.
    func testAnAccountAddedInSettingsOpensTheMailboxFromTheWelcomeScreen() async throws {
        let store = try await syncedStore()
        let auth = FakeAuth(signedIn: [Account.migratedID])
        let sync = FakeSync()
        let m = SessionModel(store: store, auth: auth, sync: sync, flush: NoFlush())
        await m.start()
        try await store.removeAccount(id: Account.migratedID)
        await m.accountsChanged()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut, got \(m.phase)") }
        m.chooseWay(.ours)

        try await store.upsertAccount(Account(id: "new", email: "new@example.com", sortIndex: 0))
        await auth.addedInSettings("new")
        m.accountSetupInSettings("new")   // Settings shows its Account Added sheet
        await m.accountsChanged()

        guard case .ready(let coordinator) = m.phase else { return XCTFail("still on the welcome screen: \(m.phase)") }
        let synced = await sync.fullSyncAccounts
        XCTAssertEqual(synced, [["new"]])
        XCTAssertEqual(m.welcome, .choice, "a later welcome screen starts over")
        XCTAssertNil(coordinator.accountSetup, "the mailbox opened a second Account Added sheet over Settings' own")
    }

    // MARK: - GRE-205 task 8 fix round 1: the guard's `.ready`-only Important

    /// A `fullSync` that hangs until released, so a test can hold `.syncing` open long enough to
    /// mutate the store underneath it. On release it reports every account it was asked about as
    /// FAILED -- modelling the real shape of this race: the account row the sync was writing into is
    /// gone by the time it tries to write, so its own sync attempt fails, whatever `LiveSync`'s exact
    /// error looks like in production.
    actor GatedFullSync: MailSyncing {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        func release() {
            released = true
            let c = continuation; continuation = nil; c?.resume()
        }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] {
            if !released {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in continuation = c }
            }
            return accounts.map { AccountSyncFailure(accountId: $0, email: nil, message: "account removed mid-sync") }
        }
        func delta() async -> [AccountSyncFailure] { [] }
        func reconcileLabels() async -> [AccountSyncFailure] { [] }
    }

    /// The review's Important: `accountsChanged()`'s `.ready`-only guard means removing the sole
    /// account while the session is `.syncing` (real and reachable -- ⌘, is a system menu item, and
    /// `services.store` is set before the sync starts, in `FarnsworthApp`) no-ops rather than acting
    /// immediately. **Asserts what actually happens end to end, not what is predicted**, per the
    /// review's own instruction: if this strands the session instead of eventually recovering, that
    /// is a real finding, not a test to edit into passing.
    func testRemovingTheLastAccountWhileSyncingLandsOnFailedThenSignsOut() async throws {
        let store = try MailStore()   // Account.migratedID exists with no sync_state -> "missing"
        let sync = GatedFullSync()
        let m = SessionModel(store: store, auth: FakeAuth(signedIn: [Account.migratedID]),
                             sync: sync, flush: NoFlush())

        let starting = Task { await m.start() }
        await waitFor { if case .syncing = m.phase { return true }; return false }

        // The Accounts pane removes the account the gated sync is still running for.
        try await store.removeAccount(id: Account.migratedID)

        // Must be a no-op here: only the task owning a phase transition may write `phase` (see
        // `accountsChanged()`'s own doc comment, GRE-270's Cancel shape).
        await m.accountsChanged()
        guard case .syncing = m.phase else {
            return XCTFail("accountsChanged() must not act while a sync owns the phase, got \(m.phase)")
        }

        // Let the gated sync finish. `missing` was captured before the removal, so it is still asked
        // about the now-deleted account, and the fake reports that account failed -- nothing
        // succeeded, so `enterData` lands `.failed` rather than `.ready`.
        await sync.release()
        await starting.value
        guard case .failed = m.phase else {
            return XCTFail("expected failed once the sync for the removed account finished, got \(m.phase)")
        }

        // Retry re-reads the (now empty) account set and, finding nobody signed in, resolves the
        // session to .signedOut on its own -- the eventual recovery for a last-account removal that
        // raced first sync.
        await m.retry()
        guard case .signedOut = m.phase else {
            return XCTFail("expected signedOut after retry with no accounts left, got \(m.phase)")
        }
    }

    // MARK: onboarding's switches (GRE-383 final review)

    /// A first sign-in starts with every service on.
    func testOnboardingForANewInstallStartsWithEveryServiceOn() async throws {
        let m = SessionModel(store: try emptyStore(), auth: FakeAuth(signedIn: []), sync: FakeSync(), flush: NoFlush())
        await m.start()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut") }
        XCTAssertEqual(m.onboardingServices, Set(GoogleService.allCases))
    }

    /// Every account's sign-in expired: onboarding signs the account in again, so its switches start
    /// from the account's own, and a service the user had switched off is not asked for again.
    func testOnboardingForASignInAgainStartsFromTheAccountsSwitches() async throws {
        let s = try emptyStore()
        try await s.setAccountEmail(id: Account.migratedID, email: "a@example.com")
        try await s.setServicesChosen(id: Account.migratedID, [.calendar], at: Date())
        let m = SessionModel(store: s, auth: FakeAuth(signedIn: []), sync: FakeSync(), flush: NoFlush())
        await m.start()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut") }
        XCTAssertEqual(m.onboardingServices, [.calendar])
    }
}

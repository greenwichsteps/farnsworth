import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-556: Settings > Accounts says each account's own state, from the facts the mailbox already
/// shows (the sidebar's download footer, the status bar's sign-in line, the sync failures), derived
/// once here and never a second way.
@MainActor
final class AccountSyncStateTests: XCTestCase {
    typealias State = AccountsSettingsModel.Row.State

    private func failure(_ id: String, needsSignIn: Bool = false, offline: Bool = false,
                         message: String = "Gmail: Backend Error") -> AccountSyncFailure {
        AccountSyncFailure(accountId: id, email: "\(id)@example.com", message: message,
                           needsSignIn: needsSignIn, offline: offline)
    }

    // MARK: Derivation

    /// Before this launch's first sync has reached the account, nothing is known yet: "Up to date"
    /// there was a guess (founder, 2026-11-26: fix it).
    func testBeforeTheFirstSyncItIsChecking() {
        XCTAssertEqual(State.of(synced: false, failure: nil, progress: nil), .checking)
    }

    /// A download or a failure is known even before the first sync finishes, and says more.
    func testAFailureOrADownloadOutranksChecking() {
        XCTAssertEqual(State.of(synced: false, failure: failure("a", offline: true), progress: nil), .offline)
        XCTAssertEqual(State.of(synced: false, failure: nil, progress: BackfillProgress(done: 1, total: 4)),
                       .syncing(done: 1, total: 4))
    }

    func testNothingReportedIsUpToDate() {
        XCTAssertEqual(State.of(synced: true, failure: nil, progress: nil), .upToDate)
    }

    func testADownloadIsSyncing() {
        XCTAssertEqual(State.of(synced: true, failure: nil, progress: BackfillProgress(done: 3, total: 9)),
                       .syncing(done: 3, total: 9))
    }

    func testAnOfflineFailureIsOffline() {
        XCTAssertEqual(State.of(synced: true, failure: failure("a", offline: true), progress: nil), .offline)
    }

    func testAnExpiredSignInIsNeedsSignIn() {
        XCTAssertEqual(State.of(synced: true, failure: failure("a", needsSignIn: true), progress: nil), .needsSignIn)
    }

    func testAnyOtherFailureKeepsItsMessage() {
        XCTAssertEqual(State.of(synced: true, failure: failure("a"), progress: nil), .failed("Gmail: Backend Error"))
    }

    /// Offline says the download has stopped, so it outranks the progress it froze.
    func testOfflineOutranksADownload() {
        XCTAssertEqual(State.of(synced: true, failure: failure("a", offline: true), progress: BackfillProgress(done: 1, total: 2)),
                       .offline)
    }

    // MARK: The line

    func testEachStateSaysOneLine() {
        XCTAssertEqual(State.upToDate.line(signingIn: false), "Up to date")
        XCTAssertEqual(State.checking.line(signingIn: false), "Checking for mail…")
        XCTAssertEqual(State.offline.line(signingIn: false), "Offline")
        XCTAssertEqual(State.needsSignIn.line(signingIn: false), "Signed out")
        XCTAssertEqual(State.needsSignIn.line(signingIn: true), "Finish signing in in your browser.")
        XCTAssertEqual(State.failed("Gmail: Backend Error").line(signingIn: false), "Could not sync")
        XCTAssertEqual(State.syncing(done: 31_200, total: 134_003).line(signingIn: false), "Downloading mail · 23%")
        XCTAssertEqual(State.syncing(done: 0, total: 0).line(signingIn: false), "Downloading mail…")
        XCTAssertEqual(State.syncing(done: 1, total: 4, updating: true).line(signingIn: false), "Updating mail · 25%")
    }

    /// One account downloading: the pane says exactly what the sidebar's footer says.
    func testTheDownloadLineIsTheSidebarFootersLine() throws {
        for (done, total) in [(31_200, 134_003), (12, 9_000), (0, 0), (9, 9)] {
            let footer = try XCTUnwrap(DownloadProgressFooter.summary(
                ["a": BackfillProgress(done: done, total: total)], accounts: []))
            XCTAssertEqual(State.syncing(done: done, total: total).line(signingIn: false), footer.line,
                           "\(done) of \(total)")
        }
    }

    /// The detail's second line, under the state: why it is so, where the state alone would alarm.
    func testOnlyTheStatesThatNeedOneExplainThemselves() {
        XCTAssertEqual(State.needsSignIn.explanation, "Google sign-in expired. Your mail is still here.")
        XCTAssertEqual(State.failed("Gmail: Backend Error").explanation, "Gmail: Backend Error")
        XCTAssertNil(State.upToDate.explanation)
        XCTAssertNil(State.checking.explanation)
        XCTAssertNil(State.offline.explanation)
        XCTAssertNil(State.syncing(done: 1, total: 2).explanation)
    }

    // MARK: On the right account

    private func store(_ ids: [String]) async throws -> MailStore {
        let s = try MailStore()
        for (i, id) in ids.enumerated() {
            try await s.upsertAccount(Account(id: id, email: "\(id)@example.com", sortIndex: i))
        }
        return s
    }

    /// Two accounts, one downloading and one up to date: each row says its own, so a state shown on
    /// the wrong account fails.
    func testTwoAccountsEachShowTheirOwnState() async throws {
        let s = try await store(["work", "home"])
        let m = AccountsSettingsModel(store: s, accounts: NoAccountManagement(),
                                      currentBackfill: { ["home": BackfillProgress(done: 50, total: 200)] },
                                      currentSynced: { ["work", "home"] })
        await m.load()
        let lines = Dictionary(uniqueKeysWithValues: m.rows.map { ($0.id, $0.state.line(signingIn: false)) })
        XCTAssertEqual(lines["home"], "Downloading mail · 25%")
        XCTAssertEqual(lines["work"], "Up to date")
    }

    /// One account offline and the other signed out, read from the mailbox's failures.
    func testOfflineAndSignedOutLandOnTheirOwnAccounts() async throws {
        let s = try await store(["work", "home", "spare"])
        let failures = [failure("work", offline: true), failure("home", needsSignIn: true)]
        let m = AccountsSettingsModel(store: s, accounts: NoAccountManagement(), currentFailures: { failures },
                                      currentSynced: { ["work", "home", "spare"] })
        await m.load()
        let states = Dictionary(uniqueKeysWithValues: m.rows.map { ($0.id, $0.state) })
        XCTAssertEqual(states["work"], .offline)
        XCTAssertEqual(states["home"], .needsSignIn)
        XCTAssertEqual(states["spare"], .upToDate)
    }

    /// Only the account the first sync has reached is up to date; the other is still being checked.
    func testEachAccountIsCheckingUntilTheFirstSyncReachesIt() async throws {
        let s = try await store(["work", "home"])
        let m = AccountsSettingsModel(store: s, accounts: NoAccountManagement(), currentSynced: { ["home"] })
        await m.load()
        let states = Dictionary(uniqueKeysWithValues: m.rows.map { ($0.id, $0.state) })
        XCTAssertEqual(states["home"], .upToDate)
        XCTAssertEqual(states["work"], .checking)
    }

    /// The mailbox records an account as synced once a sync that walked it has finished, and not
    /// before: the fact the pane reads.
    func testTheMailboxRecordsAccountsOnceTheFirstSyncFinishes() async throws {
        let s = try await store(["work", "home"])
        for id in ["work", "home"] {
            try await s.upsertAccount(Account(id: id, email: "\(id)@example.com",
                                              sortIndex: id == "work" ? 0 : 1, setupCompletedAt: .distantPast))
        }
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient(), notificationDefaults: .transient(),
                                   focusPauseDefaults: .transient(), focusAccountDirectory: .transient())
        XCTAssertEqual(c.syncedThisLaunch, [])
        await c.start()
        await c.syncNow(reconcilingLabels: false)
        XCTAssertTrue(c.syncedThisLaunch.isSuperset(of: ["work", "home"]))
        XCTAssertEqual(c.syncedThisLaunch, Set(c.knownAccounts.map(\.id)))
    }
}

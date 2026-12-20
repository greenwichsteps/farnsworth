import XCTest
@testable import FarnsworthUI
import MailStore

/// Review 2026-12-18, 5 #1: a sign-in made in the mailbox window registers the account for closed-app
/// notifications now, not at the next launch. Settings' own handlers already did.
@MainActor
final class PushRefreshOnSignInTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        var count: Int { lock.withLock { _count } }
        func bump() { lock.withLock { _count += 1 } }
    }

    private func handoff(_ counter: Counter) -> PushHandoff {
        PushHandoff(synced: { _ in }, bannered: { _ in [] }, accountsChanged: { counter.bump() })
    }

    private func session(_ auth: SessionModelTests.FakeAuth, sync: SessionModelTests.FakeSync = .init(),
                         _ counter: Counter) throws -> SessionModel {
        SessionModel(store: try MailStore(), auth: auth, sync: sync, flush: NoFlush(), pushHandoff: handoff(counter))
    }

    func testTheFirstSignInRefreshesPush() async throws {
        let counter = Counter()
        let m = try session(.init(), counter)
        await m.start()
        XCTAssertEqual(counter.count, 0, "nothing was signed in yet")
        await m.signIn(services: Set(GoogleService.allCases))
        XCTAssertEqual(counter.count, 1, "the first sign-in never reached the push schedule")
    }

    /// The account is signed in whatever its first sync did, and Try Again goes through `start()`.
    func testASignInWhoseFirstSyncFailsStillRefreshesPush() async throws {
        let counter = Counter()
        let m = try session(.init(), sync: .init(failFull: true), counter)
        await m.signIn(services: Set(GoogleService.allCases))
        XCTAssertEqual(counter.count, 1)
    }

    func testAFailedSignInDoesNot() async throws {
        let counter = Counter()
        let m = try session(.init(failSignIn: true), counter)
        await m.signIn(services: Set(GoogleService.allCases))
        XCTAssertEqual(counter.count, 0)
    }

    /// The status bar's "Sign in again to <address>.", which Settings > Sign In Again already did.
    func testSigningInAgainFromTheStatusBarRefreshesPush() async throws {
        let counter = Counter()
        let c = MailboxCoordinator(store: try MailStore(), accounts: SignInAgainUITests.Reauth(.succeed),
                                   pushHandoff: handoff(counter))
        await c.start()
        await c.signInAgain(accountID: "a")
        XCTAssertEqual(counter.count, 1)
    }

    func testASignInAgainThatFailsDoesNot() async throws {
        let counter = Counter()
        let c = MailboxCoordinator(store: try MailStore(), accounts: SignInAgainUITests.Reauth(.fail("no")),
                                   pushHandoff: handoff(counter))
        await c.start()
        await c.signInAgain(accountID: "a")
        XCTAssertEqual(counter.count, 0)
    }

    /// Categorized Inbox, chosen on the sheet, is part of what the registration carries (`hiddenFromInbox`).
    func testTheAccountAddedSheetRefreshesPush() async throws {
        let counter = Counter()
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "a@x.com", sortIndex: 0))
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient(), pushHandoff: handoff(counter))
        await c.start()
        XCTAssertNotNil(c.accountSetup, "precondition: the sheet is up")
        await c.finishAccountSetup()
        XCTAssertEqual(counter.count, 1)
    }
}

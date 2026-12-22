import XCTest
@testable import FarnsworthUI
import MailStore

/// An account whose Google sign-in expired says so and offers the fix, which keeps all of its mail
/// (founder, 2026-09-29). It used to read only "Could not sync", every 15 seconds, and the only way
/// out was Remove and Add, which threw the account's mail away and re-synced it from nothing.
@MainActor
final class SignInAgainUITests: XCTestCase {
    /// A sign-in-again that succeeds, fails, or waits on "the browser" until cancelled, and records
    /// which account it was for.
    actor Reauth: AccountManaging {
        enum Mode: Sendable { case succeed, fail(String), hang }
        struct Refused: Error, LocalizedError { let text: String; var errorDescription: String? { text } }
        let mode: Mode
        private(set) var asked: [String] = []
        private(set) var cancelled = 0
        init(_ mode: Mode) { self.mode = mode }
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {
            asked.append(id)
            switch mode {
            case .succeed: return
            case .fail(let text): throw Refused(text: text)
            case .hang:
                do { try await Task.sleep(for: .seconds(3600)) } catch { cancelled += 1; throw error }
            }
        }
    }

    private let expiredA = AccountSyncFailure(accountId: "a", email: "a@x.com",
                                              message: "Your Google sign-in has expired. Sign in again.",
                                              needsSignIn: true)
    private let offlineB = AccountSyncFailure(accountId: "b", email: "b@x.com",
                                              message: "The Internet connection appears to be offline.")

    private func waitFor(_ predicate: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    private func coordinator(_ accounts: Reauth, failures: [AccountSyncFailure]) async throws -> MailboxCoordinator {
        let c = MailboxCoordinator(store: try MailStore(), accounts: accounts, initialSyncFailures: failures)
        await c.start()
        return c
    }

    // MARK: the line

    func testTheLineSaysSignInAgainAndOutranksOtherFailures() {
        XCTAssertEqual(SyncFailureStatus.message(for: [expiredA]), "Sign in again to a@x.com.")
        XCTAssertEqual(SyncFailureStatus.message(for: [offlineB, expiredA]), "Sign in again to a@x.com.")
        let expiredB = AccountSyncFailure(accountId: "b", email: "b@x.com", message: "", needsSignIn: true)
        XCTAssertEqual(SyncFailureStatus.message(for: [expiredA, expiredB]), "2 accounts need you to sign in again.")
        XCTAssertEqual(SyncFailureStatus.message(for: [offlineB]), "Could not sync b@x.com.", "a network failure reads as before")
    }

    // MARK: the status bar

    func testTheStatusBarOffersSignInOnlyForAnExpiredAccount() async throws {
        let expired = try await coordinator(Reauth(.succeed), failures: [expiredA])
        XCTAssertEqual(expired.statusLine, "Sign in again to a@x.com.")
        // The line itself is the link (founder, 2026-11-24): no separate "Sign In…" beside it.
        XCTAssertEqual(expired.statusButton?.isLine, true)
        XCTAssertEqual(expired.statusButton?.title, "Sign in again to a@x.com.")

        let offline = try await coordinator(Reauth(.succeed), failures: [offlineB])
        XCTAssertEqual(offline.statusLine, "Could not sync b@x.com.")
        XCTAssertNil(offline.statusButton, "nothing to sign in to when the network is the problem")
    }

    func testSigningInAgainClearsTheFailureAndSyncs() async throws {
        let accounts = Reauth(.succeed)
        let c = try await coordinator(accounts, failures: [expiredA])
        await c.signInAgain(accountID: "a")
        let asked = await accounts.asked
        XCTAssertEqual(asked, ["a"])
        XCTAssertTrue(c.syncFailures.isEmpty, "the stale failure must go at once")
        XCTAssertEqual(c.statusLine, "Signed in to a@x.com.")
        XCTAssertNil(c.signInAgainTask)
    }

    /// A different mailbox picked in Google's chooser (or any other failure): the reason shows, and
    /// the account still needs signing in once that message has had its say.
    func testASignInAgainThatFailsSaysWhyAndStillNeedsSignIn() async throws {
        let refusal = "This account is a@x.com, but you signed in as c@x.com."
        let c = try await coordinator(Reauth(.fail(refusal)), failures: [expiredA])
        await c.signInAgain(accountID: "a")
        XCTAssertEqual(c.statusLine, refusal)
        XCTAssertNil(c.statusButton, "no Sign In beside a message it would read as acting on")
        XCTAssertEqual(c.syncFailures.map(\.needsSignIn), [true])
    }

    /// Closing the consent tab sends nothing back, so Cancel is the way out. It must reach the wait
    /// itself (the real one holds a loopback port), and put everything back as it was.
    func testCancelWhileTheBrowserIsOpenPutsItBack() async throws {
        let accounts = Reauth(.hang)
        let c = try await coordinator(accounts, failures: [expiredA])
        let task = Task { await c.signInAgain(accountID: "a") }
        let started = await waitFor { await accounts.asked.count == 1 }
        XCTAssertTrue(started)
        XCTAssertEqual(c.statusLine, "Finish signing in to a@x.com in your browser.")
        XCTAssertEqual(c.statusButton?.title, "Cancel")

        c.statusButton?.run()
        let unwound = await waitFor { await accounts.cancelled == 1 }
        XCTAssertTrue(unwound, "Cancel never reached the sign-in's wait")
        await task.value
        XCTAssertEqual(c.statusButton?.isLine, true, "the account still needs signing in")
        XCTAssertEqual(c.statusLine, "Sign in again to a@x.com.")
    }

    func testASecondPressWhileOneWaitsIsIgnored() async throws {
        let accounts = Reauth(.hang)
        let c = try await coordinator(accounts, failures: [expiredA])
        let first = Task { await c.signInAgain(accountID: "a") }
        _ = await waitFor { await accounts.asked.count == 1 }
        await c.signInAgain(accountID: "a")
        let asked = await accounts.asked
        XCTAssertEqual(asked.count, 1, "a second browser sign-in was started")
        c.cancelSignInAgain()
        await first.value
    }

    // MARK: Settings > Accounts

    private func settings(_ accounts: Reauth, failures: [AccountSyncFailure]) async throws -> AccountsSettingsModel {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "a", email: "a@x.com", sortIndex: 1))
        let model = AccountsSettingsModel(store: store, accounts: accounts, currentFailures: { failures })
        await model.load()
        return model
    }

    func testTheAccountsRowOffersSignInAgainAndReportsSuccess() async throws {
        let accounts = Reauth(.succeed)
        let model = try await settings(accounts, failures: [expiredA])
        XCTAssertEqual(model.rows.first { $0.id == "a" }?.state, .needsSignIn)
        var reported: [String] = []
        model.onSignedInAgain = { reported.append($0) }
        await model.signInAgain(id: "a")
        let asked = await accounts.asked
        XCTAssertEqual(asked, ["a"])
        XCTAssertEqual(reported, ["a"], "the mailbox window must hear of it, since it owns the failure")
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.signingInAgain)
    }

    func testTheAccountsRowSaysWhyASignInAgainFailed() async throws {
        let refusal = "This account is a@x.com, but you signed in as c@x.com."
        let model = try await settings(Reauth(.fail(refusal)), failures: [expiredA])
        var reported: [String] = []
        model.onSignedInAgain = { reported.append($0) }
        await model.signInAgain(id: "a")
        XCTAssertEqual(model.errorMessage, refusal)
        XCTAssertTrue(reported.isEmpty)
    }

    func testTheAccountsRowCancelReachesTheWait() async throws {
        let accounts = Reauth(.hang)
        let model = try await settings(accounts, failures: [expiredA])
        let task = Task { await model.signInAgain(id: "a") }
        _ = await waitFor { await accounts.asked.count == 1 }
        XCTAssertEqual(model.signingInAgain, "a")
        model.cancelSignInAgain()
        let unwound = await waitFor { await accounts.cancelled == 1 }
        XCTAssertTrue(unwound)
        await task.value
        XCTAssertNil(model.signingInAgain)
        XCTAssertNil(model.errorMessage, "a cancel is not an error")
    }
}

/// Review L4 (2026-11-11): a status button is withdrawn only by whoever put it up.
@MainActor
final class StatusButtonOwnershipTests: XCTestCase {
    actor Gated: AccountManaging {
        private var gate: CheckedContinuation<Void, Never>?
        private(set) var waiting = false
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {
            await withCheckedContinuation { gate = $0; waiting = true }
        }
        func release() { gate?.resume(); gate = nil }
    }

    private func waitFor(_ predicate: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    func testASignInFinishingLeavesUndoSendAlone() async throws {
        let accounts = Gated()
        let expired = AccountSyncFailure(accountId: "a", email: "a@x.com",
                                         message: "Your Google sign-in has expired. Sign in again.", needsSignIn: true)
        let c = MailboxCoordinator(store: try MailStore(), accounts: accounts, initialSyncFailures: [expired])
        await c.start()
        let signIn = Task { await c.signInAgain(accountID: "a") }
        let started = await waitFor { await accounts.waiting }
        XCTAssertTrue(started)
        XCTAssertEqual(c.statusButton?.title, "Cancel")
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 30))
        XCTAssertEqual(c.statusButton?.title, "Undo Send")
        await accounts.release()
        await signIn.value
        XCTAssertEqual(c.statusAction?.title, "Undo Send", "the sign-in finishing took Undo Send's button away mid-hold")
    }
}

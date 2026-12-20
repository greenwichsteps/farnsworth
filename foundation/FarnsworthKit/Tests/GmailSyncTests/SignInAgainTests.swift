import XCTest
import GmailAPI
@testable import GmailSync
import MailStore

/// An expired Google sign-in, as sync reports it and as signing in again checks it (founder,
/// 2026-09-29).
final class SignInAgainTests: XCTestCase {
    private struct Offline: Error, LocalizedError { var errorDescription: String? { "The Internet connection appears to be offline." } }

    private func twoAccounts() async throws -> MailStore {
        let store = try MailStore()
        try await store.setAccountEmail(id: Account.migratedID, email: "a@example.com")
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        return store
    }

    // MARK: the fan-out says WHICH failure it was

    /// Decided from the error, not the prose: once it is a sentence, "sign in again" and "Gmail is
    /// unreachable" cannot be told apart, and the status bar and Settings need to.
    func testOnlyAnExpiredSignInIsReportedAsNeedingSignIn() async throws {
        let store = try await twoAccounts()
        let failures = await AccountFanOut(store: store).each { account in
            if account.id == Account.migratedID { throw SignInExpired() }
            throw Offline()
        }
        let byAccount = Dictionary(uniqueKeysWithValues: failures.map { ($0.accountId ?? "", $0.needsSignIn) })
        XCTAssertEqual(byAccount[Account.migratedID], true)
        XCTAssertEqual(byAccount["second"], false, "a network failure must not tell anyone to sign in again")
    }

    /// GRE-580 re-review: the public log summary is made from the ERROR where it is caught, so Gmail's
    /// status and reason survive while the prose (which can quote an address) does not.
    func testTheFailureCarriesASummaryOfTheErrorNotItsProse() async throws {
        let store = try await twoAccounts()
        let body = #"{"error":{"code":400,"message":"Invalid To header: lee@example.com","errors":[{"reason":"invalidArgument"}]}}"#
        let failures = await AccountFanOut(store: store).each { account in
            if account.id == Account.migratedID { throw GmailError.http(status: 400, body: body) }
            throw GmailError.pagingStalled
        }
        let byAccount = Dictionary(uniqueKeysWithValues: failures.map { ($0.accountId ?? "", $0) })
        XCTAssertEqual(byAccount[Account.migratedID]?.logSummary, "HTTP 400 invalidArgument")
        XCTAssertEqual(byAccount["second"]?.logSummary, "pagingStalled")
        XCTAssertTrue(byAccount[Account.migratedID]?.message.contains("lee@example.com") ?? false,
                      "the prose still says it, for the private half and the UI")
        for f in failures { XCTAssertFalse(f.logSummary.contains("@")) }
    }

    // MARK: signing in again must be to the SAME mailbox

    func testTheSameMailboxIsAcceptedWhateverItsCase() async throws {
        let store = try await twoAccounts()
        try await AccountManager(store: store).confirmSameMailbox(accountID: "second", signedInAs: "B@Example.com")
    }

    /// A different pick in Google's chooser must be refused, naming both addresses.
    func testADifferentMailboxIsRefused() async throws {
        let store = try await twoAccounts()
        do {
            try await AccountManager(store: store).confirmSameMailbox(accountID: "second", signedInAs: "c@example.com")
            XCTFail("a different mailbox was accepted")
        } catch let error as AccountManager.AccountError {
            XCTAssertEqual(error, .signedInAsAnotherMailbox(expected: "b@example.com", signedInAs: "c@example.com"))
        }
    }

    /// An account whose address never resolved cannot be compared, and refusing would leave it no way
    /// back; but it must not take a mailbox ANOTHER account already has.
    func testAnUnresolvedAccountTakesAnyMailboxExceptAnotherAccountsOwn() async throws {
        let store = try await twoAccounts()
        try await store.upsertAccount(Account(id: "third", sortIndex: 2))   // address never resolved
        let manager = AccountManager(store: store)
        try await manager.confirmSameMailbox(accountID: "third", signedInAs: "new@example.com")
        do {
            try await manager.confirmSameMailbox(accountID: "third", signedInAs: "a@example.com")
            XCTFail("an unresolved account took another account's mailbox")
        } catch let error as AccountManager.AccountError {
            XCTAssertEqual(error, .mailboxAlreadyOpen(signedInAs: "a@example.com"))
        }
    }
}

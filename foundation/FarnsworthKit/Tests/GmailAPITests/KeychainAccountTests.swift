import XCTest
import Security
@testable import GmailAPI

/// Which Keychain entry an account's refresh token lives in (GRE-205, per-account auth).
///
/// The rule is small and the cost of getting it wrong is not: the wrong answer for the first account
/// hides a token that is already on disk (a forced re-consent), and a colliding answer for a second
/// account signs one mailbox in as another.
final class KeychainAccountTests: XCTestCase {
    /// The founder's token is on their machine under the single-account key. If this ever changes,
    /// their next launch cannot find it and asks them to sign in again for no reason.
    func testTheFirstAccountKeepsThePreMultiAccountKey() {
        XCTAssertEqual(Keychain.refreshTokenAccount(forAccountID: "primary", legacyID: "primary"),
                       "refresh_token_compose")
    }

    /// The default `GoogleOAuth` is the one every existing call site builds, so the grandfathering
    /// has to survive the whole path from that initializer, not just the function above.
    func testADefaultGoogleOAuthReadsTheExistingToken() {
        XCTAssertEqual(GoogleOAuth().keychainAccount, "refresh_token_compose")
    }

    func testASecondAccountGetsItsOwnEntry() {
        let second = Keychain.refreshTokenAccount(forAccountID: "acct-2", legacyID: "primary")
        XCTAssertEqual(second, "refresh_token_account_acct-2")
        XCTAssertNotEqual(second, "refresh_token_compose")
        XCTAssertEqual(GoogleOAuth(accountID: "acct-2", legacyAccountID: "primary").keychainAccount, second)
    }

    /// The collision the `account_` prefix exists to make impossible. With a bare
    /// `refresh_token_\(id)` an account whose id is "compose" would land on the first account's
    /// entry and silently inherit its mailbox.
    func testNoSecondAccountCanReachTheLegacyEntry() {
        for id in ["compose", "Compose", "primary "] {
            XCTAssertNotEqual(Keychain.refreshTokenAccount(forAccountID: id, legacyID: "primary"),
                              "refresh_token_compose",
                              "account id \(id) reached the first account's Keychain entry")
        }
    }

    func testTwoAccountsNeverShareAnEntry() {
        let ids = ["primary", "acct-2", "acct-3", "compose"]
        let entries = ids.map { Keychain.refreshTokenAccount(forAccountID: $0, legacyID: "primary") }
        XCTAssertEqual(Set(entries).count, ids.count)
    }

    /// The legacy id is whatever the caller says it is, not the literal "primary": a store whose
    /// migrated account were named differently must still find the existing token.
    func testTheLegacyEntryFollowsTheLegacyIDTheCallerNames() {
        XCTAssertEqual(Keychain.refreshTokenAccount(forAccountID: "zero", legacyID: "zero"),
                       "refresh_token_compose")
        XCTAssertEqual(Keychain.refreshTokenAccount(forAccountID: "primary", legacyID: "zero"),
                       "refresh_token_account_primary")
    }

    /// GRE-284 step 3: only "interaction not allowed" is a lock; a missing token is not.
    func testProbeClassifiesKeychainStatuses() {
        XCTAssertEqual(KeychainStore.Probe.classify(errSecSuccess), .present)
        XCTAssertEqual(KeychainStore.Probe.classify(errSecItemNotFound), .absent)
        XCTAssertEqual(KeychainStore.Probe.classify(errSecInteractionNotAllowed), .locked)
        XCTAssertEqual(KeychainStore.Probe.classify(errSecAuthFailed), .other)
    }
}

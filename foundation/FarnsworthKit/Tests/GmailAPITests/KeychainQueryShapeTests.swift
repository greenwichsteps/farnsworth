import XCTest
import Security
@testable import GmailAPI

final class KeychainQueryShapeTests: XCTestCase {
    func testLoginQueryExplicitlyExcludesDataProtectionKeychain() {
        let q = KeychainStore.login.base("a")
        XCTAssertEqual(q[kSecUseDataProtectionKeychain as String] as? Bool, false)
        XCTAssertNil(q[kSecAttrAccessGroup as String])
    }

    func testSharedQueryUsesDataProtectionKeychainAndGroup() {
        let q = KeychainStore.shared.base("a")
        XCTAssertEqual(q[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(q[kSecAttrAccessGroup as String] as? String, KeychainStore.sharedAccessGroup)
    }

    /// A rewrite updates the item in place (no moment where it is missing, which the notification
    /// extension could read as "absent"), and the update carries the store's lock class, so an
    /// item an older build wrote under another class moves on that write.
    func testUpdateCarriesTheValueAndTheLockClass() {
        let attrs = KeychainStore.shared.updateAttributes("v")
        XCTAssertEqual(attrs[kSecValueData as String] as? Data, Data("v".utf8))
        XCTAssertEqual(attrs[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    /// Only the shared data-protection group updates in place: access there is the entitlement's.
    /// A login-keychain item keeps whoever made it's access list, so a rewrite there deletes and
    /// adds, and the new item trusts this app alone (security review, 2026-11-29).
    func testOnlyTheSharedGroupUpdatesInPlace() {
        XCTAssertTrue(KeychainStore.shared.updatesInPlace)
        XCTAssertFalse(KeychainStore.login.updatesInPlace)
    }

    /// The non-secret push values stay readable after first unlock, so the notification extension
    /// can read them on a locked Mac (GRE-284 step 3).
    func testSharedStateWritesAfterFirstUnlock() {
        XCTAssertEqual(KeychainStore.sharedState.updateAttributes("v")[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    /// Refresh tokens are readable after the first unlock since boot too, so a locked Mac's
    /// extension can name sender and subject (founder, 2026-11-30, ruling R9).
    func testSharedTokensWriteAfterFirstUnlock() {
        XCTAssertEqual(KeychainStore.shared.updateAttributes("v")[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(KeychainStore.shared.writeClass, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    /// The tokens' store and the push values' store are one store under two names.
    func testSharedAndSharedStateAreTheSameStore() {
        XCTAssertEqual(KeychainStore.shared.accessGroup, KeychainStore.sharedState.accessGroup)
        XCTAssertEqual(KeychainStore.shared.writeClass, KeychainStore.sharedState.writeClass)
    }

    /// The legacy login keychain keeps its class: tokens there are only ever moved out.
    func testLoginKeepsWhenUnlocked() {
        XCTAssertEqual(KeychainStore.login.writeClass, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    /// A search that named a class would miss items written under the other one, so an item step 2
    /// wrote as WhenUnlocked would be lost on upgrade instead of moving class on its next write.
    func testNoSearchQueryNamesAClass() {
        for store in [KeychainStore.login, .shared, .sharedState] {
            XCTAssertNil(store.base("a")[kSecAttrAccessible as String])
            XCTAssertNil(store.base()[kSecAttrAccessible as String])
        }
        XCTAssertEqual(KeychainStore.sharedState.base("a")[kSecAttrAccessGroup as String] as? String,
                       KeychainStore.sharedAccessGroup)
        XCTAssertTrue(KeychainStore.sharedState.updatesInPlace)
    }
}

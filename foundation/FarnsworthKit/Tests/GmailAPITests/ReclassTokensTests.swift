import Foundation
import Security
import XCTest
@testable import GmailAPI

/// A shared group in memory that remembers each item's lock class, the way the data-protection
/// keychain does: a write stores the store's own class.
final class InMemoryClassedStore: TokenClassStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: (value: String, cls: String)] = [:]
    let writeClass: String
    var failsWrites = false
    var failsList = false
    /// Accounts whose class cannot be read (an item the keychain refuses).
    var unreadableClass: Set<String> = []
    private(set) var writes: [String] = []

    init(writeClass: String = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String) {
        self.writeClass = writeClass
    }

    /// An item as an older build left it, under `cls`.
    func plant(_ value: String, account: String, cls: String) {
        lock.withLock { items[account] = (value, cls) }
    }

    func storedClass(_ account: String) -> String? { lock.withLock { items[account]?.cls } }

    func get(_ account: String) -> String? { lock.withLock { items[account]?.value } }

    @discardableResult func set(_ value: String, account: String) -> Bool {
        lock.withLock {
            writes.append(account)
            guard !failsWrites else { return false }
            items[account] = (value, writeClass)
            return true
        }
    }

    func delete(_ account: String) { lock.withLock { _ = items.removeValue(forKey: account) } }

    func listAccounts(withPrefix prefix: String) -> [String]? {
        lock.withLock { failsList ? nil : items.keys.filter { $0.hasPrefix(prefix) }.sorted() }
    }

    func accessibleClass(_ account: String) -> String? {
        lock.withLock { unreadableClass.contains(account) ? nil : items[account]?.cls }
    }
}

/// Founder 2026-11-30 (ruling R9): refresh tokens already in the shared group move once to
/// after-first-unlock at launch, in place, and only when they are not there yet.
final class ReclassTokensTests: XCTestCase {
    private let whenUnlocked = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
    private let afterFirst = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
    private let legacy = Keychain.legacyRefreshTokenAccount
    private let second = Keychain.refreshTokenAccount(forAccountID: "acct-2", legacyID: "legacy")

    func testAWhenUnlockedTokenMovesAndKeepsItsValue() {
        let store = InMemoryClassedStore()
        store.plant("tok-1", account: legacy, cls: whenUnlocked)
        let counts = Keychain.reclassTokens(in: store)
        XCTAssertEqual(counts, Keychain.ReclassCounts(moved: 1, already: 0, failed: 0))
        XCTAssertEqual(store.storedClass(legacy), afterFirst)
        XCTAssertEqual(store.get(legacy), "tok-1")
    }

    /// Two accounts, one per class: only the old-class one is written.
    func testOnlyTheOldClassTokenIsWritten() {
        let store = InMemoryClassedStore()
        store.plant("tok-1", account: legacy, cls: afterFirst)
        store.plant("tok-2", account: second, cls: whenUnlocked)
        let counts = Keychain.reclassTokens(in: store)
        XCTAssertEqual(counts, Keychain.ReclassCounts(moved: 1, already: 1, failed: 0))
        XCTAssertEqual(store.writes, [second])
        XCTAssertEqual(store.get(legacy), "tok-1")
        XCTAssertEqual(store.get(second), "tok-2")
        XCTAssertEqual(store.storedClass(second), afterFirst)
    }

    func testASecondRunWritesNothing() {
        let store = InMemoryClassedStore()
        store.plant("tok-1", account: legacy, cls: whenUnlocked)
        store.plant("tok-2", account: second, cls: whenUnlocked)
        _ = Keychain.reclassTokens(in: store)
        let writesAfterFirstRun = store.writes.count
        let counts = Keychain.reclassTokens(in: store)
        XCTAssertEqual(counts, Keychain.ReclassCounts(moved: 0, already: 2, failed: 0))
        XCTAssertEqual(store.writes.count, writesAfterFirstRun)
    }

    /// The push values share the group; they are not tokens and are not touched here.
    func testPushValuesAreLeftAlone() {
        let store = InMemoryClassedStore()
        store.plant("{}", account: "push_keyindex", cls: whenUnlocked)
        store.plant("tok-1", account: legacy, cls: whenUnlocked)
        let counts = Keychain.reclassTokens(in: store)
        XCTAssertEqual(counts, Keychain.ReclassCounts(moved: 1, already: 0, failed: 0))
        XCTAssertEqual(store.storedClass("push_keyindex"), whenUnlocked)
        XCTAssertEqual(store.writes, [legacy])
    }

    /// A refused write leaves the token as it was (the update is in place) and counts as failed.
    func testARefusedWriteCountsFailedAndKeepsTheToken() {
        let store = InMemoryClassedStore()
        store.plant("tok-1", account: legacy, cls: whenUnlocked)
        store.failsWrites = true
        let counts = Keychain.reclassTokens(in: store)
        XCTAssertEqual(counts, Keychain.ReclassCounts(moved: 0, already: 0, failed: 1))
        XCTAssertEqual(store.get(legacy), "tok-1")
        XCTAssertEqual(store.storedClass(legacy), whenUnlocked)
    }

    /// A class that cannot be read is not guessed at: nothing is written.
    func testAnUnreadableClassCountsFailedWithoutAWrite() {
        let store = InMemoryClassedStore()
        store.plant("tok-1", account: legacy, cls: whenUnlocked)
        store.unreadableClass = [legacy]
        let counts = Keychain.reclassTokens(in: store)
        XCTAssertEqual(counts, Keychain.ReclassCounts(moved: 0, already: 0, failed: 1))
        XCTAssertEqual(store.writes, [])
    }

    /// A listing that failed (a locked keychain) is not "no tokens": the caller logs a skip.
    func testAFailedListingIsNil() {
        let store = InMemoryClassedStore()
        store.plant("tok-1", account: legacy, cls: whenUnlocked)
        store.failsList = true
        XCTAssertNil(Keychain.reclassTokens(in: store))
        XCTAssertEqual(store.writes, [])
    }

    /// The decision alone: only the store's own class is "already".
    func testTheDecision() {
        XCTAssertFalse(Keychain.needsReclass(storedClass: afterFirst, writeClass: afterFirst))
        XCTAssertTrue(Keychain.needsReclass(storedClass: whenUnlocked, writeClass: afterFirst))
    }
}

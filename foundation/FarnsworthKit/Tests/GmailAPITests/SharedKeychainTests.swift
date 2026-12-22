import Foundation
import XCTest
@testable import GmailAPI

/// A secret store in memory, so no test touches the real keychain.
final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]
    private var _failsWrites = false

    /// When true, `set` stores nothing and returns false, the way the shared keychain answers a
    /// build without the access-group entitlement.
    var failsWrites: Bool {
        get { lock.withLock { _failsWrites } }
        set { lock.withLock { _failsWrites = newValue } }
    }

    private var _failsReads = false

    /// When true, reads fail the way a locked data-protection keychain does: `get` finds nothing
    /// and `listAccounts` answers nil (a failed read), not an empty list.
    var failsReads: Bool {
        get { lock.withLock { _failsReads } }
        set { lock.withLock { _failsReads = newValue } }
    }

    private var _isLocked = false
    private var _sealed: Set<String> = []

    /// When true, the store answers as a locked Mac's data-protection keychain does with some items
    /// written WhenUnlocked (`sealedWhileLocked`): those cannot be read, a search over everything
    /// fails (nil), and `listReadable` lists the rest as incomplete.
    var isLocked: Bool {
        get { lock.withLock { _isLocked } }
        set { lock.withLock { _isLocked = newValue } }
    }

    var sealedWhileLocked: Set<String> {
        get { lock.withLock { _sealed } }
        set { lock.withLock { _sealed = newValue } }
    }

    func get(_ account: String) -> String? {
        lock.withLock { _failsReads || (_isLocked && _sealed.contains(account)) ? nil : items[account] }
    }

    @discardableResult
    func set(_ value: String, account: String) -> Bool {
        lock.withLock {
            guard !_failsWrites else { return false }
            items[account] = value
            return true
        }
    }

    func delete(_ account: String) { lock.withLock { _ = items.removeValue(forKey: account) } }

    func listAccounts(withPrefix prefix: String) -> [String]? {
        lock.withLock { _failsReads || _isLocked ? nil : items.keys.filter { $0.hasPrefix(prefix) }.sorted() }
    }

    func listReadable(withPrefix prefix: String) -> ReadableListing? {
        lock.withLock {
            guard !_failsReads else { return nil }
            let names = items.keys.filter { $0.hasPrefix(prefix) && !(_isLocked && _sealed.contains($0)) }.sorted()
            return ReadableListing(names: names, complete: !_isLocked)
        }
    }
}

/// The refresh tokens move from the login keychain to the shared data-protection keychain
/// (GRE-284 step 2). Each token is the founder's only copy of a sign-in, so the move must never
/// leave a token in neither place.
final class SharedKeychainTests: XCTestCase {
    private let account = Keychain.legacyRefreshTokenAccount
    private var shared: InMemorySecretStore!
    private var login: InMemorySecretStore!
    private var saved: (shared: any SecretStore, login: any SecretStore)!

    override func setUp() {
        super.setUp()
        saved = Keychain.stores
        shared = InMemorySecretStore()
        login = InMemorySecretStore()
        Keychain.stores = (shared: shared, login: login)
    }

    override func tearDown() {
        Keychain.stores = saved
        super.tearDown()
    }

    func testMigrateMovesTokenAndDeletesLegacy() {
        login.set("r1", account: account)
        XCTAssertEqual(Keychain.migrateToShared(account: account), .moved)
        XCTAssertEqual(shared.get(account), "r1")
        XCTAssertNil(login.get(account))
    }

    func testMigrateKeepsLegacyWhenSharedWriteFails() {
        login.set("r1", account: account)
        shared.failsWrites = true
        XCTAssertEqual(Keychain.migrateToShared(account: account), .sharedUnavailable)
        XCTAssertEqual(login.get(account), "r1")
        XCTAssertNil(shared.get(account))
        XCTAssertEqual(Keychain.get(account: account), "r1")
    }

    func testGetPrefersSharedThenFallsBackToLogin() {
        shared.set("a", account: account)
        login.set("b", account: account)
        XCTAssertEqual(Keychain.get(account: account), "a")
        shared.delete(account)
        XCTAssertEqual(Keychain.get(account: account), "b")
    }

    func testSetWritesSharedAndClearsLogin() {
        login.set("old", account: account)
        Keychain.set("r2", account: account)
        XCTAssertEqual(shared.get(account), "r2")
        XCTAssertNil(login.get(account))

        shared.delete(account)
        shared.failsWrites = true
        Keychain.set("r3", account: account)
        XCTAssertEqual(login.get(account), "r3")
        XCTAssertNil(shared.get(account))
        XCTAssertEqual(Keychain.get(account: account), "r3")
    }

    func testDeleteClearsBoth() {
        shared.set("a", account: account)
        login.set("b", account: account)
        Keychain.delete(account: account)
        XCTAssertNil(shared.get(account))
        XCTAssertNil(login.get(account))
        XCTAssertNil(Keychain.get(account: account))
    }

    func testMigrateIsIdempotent() {
        login.set("r1", account: account)
        XCTAssertEqual(Keychain.migrateToShared(account: account), .moved)
        XCTAssertEqual(Keychain.migrateToShared(account: account), .alreadyShared)
        XCTAssertEqual(shared.get(account), "r1")
        XCTAssertNil(login.get(account))
    }

    func testMigrateWithNothingAnywhere() {
        XCTAssertEqual(Keychain.migrateToShared(account: account), .nothingToMove)
        XCTAssertNil(shared.get(account))
        XCTAssertNil(login.get(account))
    }

    /// The app quit between the shared write and the login delete: both hold the token.
    func testInterruptedMigrationStillReads() {
        shared.set("r1", account: account)
        login.set("r1", account: account)
        XCTAssertEqual(Keychain.get(account: account), "r1")
        XCTAssertEqual(Keychain.migrateToShared(account: account), .alreadyShared)
        XCTAssertEqual(shared.get(account), "r1")
        XCTAssertNil(login.get(account))
    }

    /// Both copies exist and DIFFER. Neither can be proven stale from here, so nothing is deleted.
    func testMigrateNeverDeletesALoginCopyThatDiffers() {
        shared.set("s", account: account)
        login.set("l", account: account)
        XCTAssertEqual(Keychain.migrateToShared(account: account), .alreadyShared)
        XCTAssertEqual(shared.get(account), "s")
        XCTAssertEqual(login.get(account), "l")
    }

    /// A write that reports success but reads back wrong must not cost the login copy.
    func testMigrateKeepsLegacyWhenReadBackDiffers() {
        let lying = ReadBackLiesStore()
        Keychain.stores = (shared: lying, login: login)
        login.set("r1", account: account)
        XCTAssertEqual(Keychain.migrateToShared(account: account), .sharedUnavailable)
        XCTAssertEqual(login.get(account), "r1")
        XCTAssertEqual(Keychain.get(account: account), "r1")
    }

    /// If a login-keychain delete ever matched the shared item too, the token would be in
    /// neither place. The move must notice and put it back.
    func testMigrateRestoresLoginWhenLoginDeleteAlsoRemovesShared() {
        let leaky = LeakyDeleteStore(inner: login, alsoDeletesFrom: shared)
        Keychain.stores = (shared: shared, login: leaky)
        login.set("r1", account: account)
        XCTAssertEqual(Keychain.migrateToShared(account: account), .sharedUnavailable)
        XCTAssertEqual(login.get(account), "r1")
        XCTAssertEqual(Keychain.get(account: account), "r1")
    }

    func testInterruptedMigrationRestoresLoginWhenLoginDeleteAlsoRemovesShared() {
        let leaky = LeakyDeleteStore(inner: login, alsoDeletesFrom: shared)
        Keychain.stores = (shared: shared, login: leaky)
        shared.set("r1", account: account)
        login.set("r1", account: account)
        XCTAssertEqual(Keychain.migrateToShared(account: account), .sharedUnavailable)
        XCTAssertEqual(Keychain.get(account: account), "r1")
    }

    /// The worst case: the login delete also took the shared copy AND the login keychain then
    /// refuses the token back. The token is in neither keychain, and the launch log must say so.
    func testMigrateReportsLostWhenTheRestoreAlsoFails() {
        let leaky = LeakyDeleteStore(inner: login, alsoDeletesFrom: shared)
        Keychain.stores = (shared: shared, login: leaky)
        login.set("r1", account: account)
        leaky.failsWritesAfterDelete = true
        XCTAssertEqual(Keychain.migrateToShared(account: account), .lost)
    }

    /// The notification extension reads the shared keychain only: a login-keychain item belongs to
    /// the app, and reading it from another process can ask the user to allow access.
    func testSharedOnlyIgnoresTheLoginKeychain() {
        login.set("r1", account: account)
        Keychain.useSharedKeychainOnly()
        XCTAssertNil(Keychain.get(account: account))
        Keychain.set("r2", account: account)
        XCTAssertEqual(shared.get(account), "r2")
        XCTAssertEqual(login.get(account), "r1", "the login copy is not the extension's to touch")
    }

    func testListAccountsDistinguishesAFailedReadFromNothing() {
        let store = InMemorySecretStore()
        XCTAssertEqual(store.listAccounts(withPrefix: "p_"), [])
        store.set("v", account: "p_1")
        store.set("v", account: "q_1")
        XCTAssertEqual(store.listAccounts(withPrefix: "p_"), ["p_1"])
        XCTAssertEqual(store.accounts(withPrefix: "p_"), ["p_1"])
        store.failsReads = true
        XCTAssertNil(store.listAccounts(withPrefix: "p_"))
        XCTAssertEqual(store.accounts(withPrefix: "p_"), [])
    }

    func testSetRestoresLoginWhenLoginDeleteAlsoRemovesShared() {
        let leaky = LeakyDeleteStore(inner: login, alsoDeletesFrom: shared)
        Keychain.stores = (shared: shared, login: leaky)
        Keychain.set("r2", account: account)
        XCTAssertEqual(login.get(account), "r2")
        XCTAssertEqual(Keychain.get(account: account), "r2")
    }

    /// A shared write that reads back a different value must not shadow the new token.
    func testSetDropsASharedCopyThatReadsBackDifferent() {
        let garbling = GarblingStore()
        Keychain.stores = (shared: garbling, login: login)
        Keychain.set("r2", account: account)
        XCTAssertNil(garbling.get(account))
        XCTAssertEqual(login.get(account), "r2")
        XCTAssertEqual(Keychain.get(account: account), "r2")
    }
}

/// A login store whose delete also removes the same account from another store: the failure the
/// shared/login split assumes cannot happen.
private final class LeakyDeleteStore: SecretStore, @unchecked Sendable {
    let inner: InMemorySecretStore
    let other: InMemorySecretStore
    /// When true, every write after the first delete fails (the restore is refused too).
    var failsWritesAfterDelete = false
    init(inner: InMemorySecretStore, alsoDeletesFrom other: InMemorySecretStore) {
        self.inner = inner
        self.other = other
    }
    func get(_ account: String) -> String? { inner.get(account) }
    func set(_ value: String, account: String) -> Bool { inner.set(value, account: account) }
    func delete(_ account: String) {
        inner.delete(account)
        other.delete(account)
        if failsWritesAfterDelete { inner.failsWrites = true }
    }
    func listAccounts(withPrefix prefix: String) -> [String]? { inner.listAccounts(withPrefix: prefix) }
}

/// Stores something other than what it was given, and reads that back.
private final class GarblingStore: SecretStore {
    let inner = InMemorySecretStore()
    func get(_ account: String) -> String? { inner.get(account) }
    func set(_ value: String, account: String) -> Bool { inner.set("garbled-" + value, account: account) }
    func delete(_ account: String) { inner.delete(account) }
    func listAccounts(withPrefix prefix: String) -> [String]? { inner.listAccounts(withPrefix: prefix) }
}

/// Accepts every write and reads nothing back.
private final class ReadBackLiesStore: SecretStore {
    func get(_ account: String) -> String? { nil }
    func set(_ value: String, account: String) -> Bool { true }
    func delete(_ account: String) {}
    func listAccounts(withPrefix prefix: String) -> [String]? { [] }
}


/// Security review of 51a7d6ec, 2: a build that HAS the keychain group never puts a token in the login
/// keychain, which every older build reads; only a build without the group (an outside build) does.
final class LoginFallbackTests: XCTestCase {
    private final class EntitledFailingStore: ProbingSecretStore, @unchecked Sendable {
        func get(_ account: String) -> String? { nil }
        func set(_ value: String, account: String) -> Bool { false }
        func delete(_ account: String) {}
        func listAccounts(withPrefix prefix: String) -> [String]? { [] }
        func probe(_ account: String) -> KeychainStore.Probe { .other }
    }

    private var saved: (shared: any SecretStore, login: any SecretStore)!
    override func setUp() { saved = Keychain.stores }
    override func tearDown() { Keychain.stores = saved }

    func testAnEntitledBuildDoesNotFallBackToTheLoginKeychain() {
        let login = InMemorySecretStore()
        Keychain.stores = (shared: EntitledFailingStore(), login: login)
        Keychain.set("tok", account: "refresh_token_compose")
        XCTAssertNil(login.get("refresh_token_compose"))
    }
}

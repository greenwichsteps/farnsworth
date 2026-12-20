import XCTest
@testable import FarnsworthUI

/// An in-memory `PushSecretStore`, so no test touches the real keychain.
final class InMemoryPushStore: PushSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]
    var failsWrites = false
    /// Only the listing answers nil (single-item reads work), as a mixed-class group may on a locked Mac.
    var failsListings = false
    /// Refuses only writes to names with this prefix.
    var failsWritesWithPrefix: String?

    /// Reads fail the way a locked data-protection keychain does: `get` finds nothing and the
    /// listing answers nil.
    var failsReads: Bool {
        get { lock.withLock { _failsReads } }
        set { lock.withLock { _failsReads = newValue } }
    }
    private var _failsReads = false

    func get(_ account: String) -> String? { lock.withLock { _failsReads ? nil : items[account] } }
    @discardableResult func set(_ value: String, account: String) -> Bool {
        lock.withLock {
            if failsWrites { return false }
            if let prefix = failsWritesWithPrefix, account.hasPrefix(prefix) { return false }
            items[account] = value
            return true
        }
    }
    func delete(_ account: String) { lock.withLock { _ = items.removeValue(forKey: account) } }
    func listAccounts(withPrefix prefix: String) -> [String]? {
        lock.withLock { (_failsReads || failsListings) ? nil : items.keys.filter { $0.hasPrefix(prefix) }.sorted() }
    }
    var allNames: [String] { lock.withLock { items.keys.sorted() } }
}

/// GRE-284 step 2: the small state the notification extension reads, kept in the shared keychain.
final class PushStateTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        suite = "PushStateTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func ref(_ id: String, key: String, inboxOnly: Bool = true) -> PushAccountRef {
        PushAccountRef(accountID: id, legacyAccountID: "legacy", pushKey: key, inboxOnly: inboxOnly)
    }

    func testRefRoundTripsByAccountAndByKey() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref("a1", key: "k1"))
        state.setRef(ref("a2", key: "k2", inboxOnly: false))
        XCTAssertEqual(state.ref(accountID: "a1"), ref("a1", key: "k1"))
        XCTAssertEqual(state.ref(pushKey: "k2"), ref("a2", key: "k2", inboxOnly: false))
        XCTAssertNil(state.ref(pushKey: "nope"))
        XCTAssertNil(state.ref(accountID: "a3"))
        XCTAssertEqual(store.allNames, ["push_account_a1", "push_account_a2", "push_keyindex"])
    }

    func testLookupReportsUnreadableWhenReadsFail() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref("a1", key: "k1"))
        XCTAssertEqual(state.lookup(pushKey: "k1"), .found(ref("a1", key: "k1")))
        XCTAssertEqual(state.lookup(pushKey: "nope"), .absent)
        store.failsReads = true
        XCTAssertEqual(state.lookup(pushKey: "k1"), .unreadable)
        XCTAssertEqual(state.lookup(pushKey: "nope"), .unreadable)
        XCTAssertNil(state.ref(pushKey: "k1"))
    }

    // MARK: the lock-readable key index (GRE-284 step 3, ruling R7)

    func testLookupFindsARefByIndexWhenListingsFail() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref("a1", key: "k1"))
        state.setRef(ref("a2", key: "k2"))
        store.failsListings = true  // a locked Mac: the group listing fails whole, single gets work
        XCTAssertEqual(state.lookup(pushKey: "k2"), .found(ref("a2", key: "k2")))
        XCTAssertEqual(state.lookup(pushKey: "k1"), .found(ref("a1", key: "k1")))
        XCTAssertEqual(state.lookup(pushKey: "nope"), .unreadable, "an unknown key still needs the listing")
    }

    func testSetRefWritesTheIndexAndARotatedKeyReplacesTheOldEntry() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref("a1", key: "k1"))
        state.setRef(ref("a2", key: "k2"))
        XCTAssertTrue(store.allNames.contains("push_keyindex"))
        XCTAssertEqual(indexJSON(store), ["k1": "a1", "k2": "a2"])
        state.setRef(ref("a1", key: "k1b"))
        XCTAssertEqual(indexJSON(store), ["k1b": "a1", "k2": "a2"])
        store.failsListings = true
        XCTAssertEqual(state.lookup(pushKey: "k1b"), .found(ref("a1", key: "k1b")))
        XCTAssertEqual(state.lookup(pushKey: "k1"), .unreadable, "the old key is gone from the index")
    }

    func testRemoveRefRemovesTheIndexEntry() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref("a1", key: "k1"))
        state.setRef(ref("a2", key: "k2"))
        state.removeRef(accountID: "a1")
        XCTAssertEqual(indexJSON(store), ["k2": "a2"])
        store.failsListings = true
        XCTAssertEqual(state.lookup(pushKey: "k1"), .unreadable)
    }

    func testNoIndexFallsBackToTheListing() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref("a1", key: "k1"))
        store.delete("push_keyindex")  // an install from before the index
        XCTAssertEqual(state.lookup(pushKey: "k1"), .found(ref("a1", key: "k1")))
        XCTAssertEqual(state.lookup(pushKey: "nope"), .absent)
        store.failsListings = true
        XCTAssertEqual(state.lookup(pushKey: "k1"), .unreadable)
    }

    func testStaleIndexEntryFallsBackToTheListing() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref("a1", key: "k1"))
        store.delete("push_account_a1")  // the ref is gone, the index still names it
        XCTAssertEqual(state.lookup(pushKey: "k1"), .absent, "the listing decides, not the index")
        store.failsListings = true
        XCTAssertEqual(state.lookup(pushKey: "k1"), .unreadable)
        // An entry whose ref now carries another key does not answer either.
        store.failsListings = false
        store.set(#"{"k9":"a1"}"#, account: "push_keyindex")
        state.setRef(ref("a1", key: "k1"))
        store.set(#"{"k9":"a1"}"#, account: "push_keyindex")
        XCTAssertEqual(state.lookup(pushKey: "k9"), .absent)
    }

    private func indexJSON(_ store: InMemoryPushStore) -> [String: String]? {
        store.get("push_keyindex").flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
    }

    func testLookupIsUnreadableWhenAListedItemCannotBeRead() {
        // Listing works (names are attributes) but the secret value cannot be read.
        final class ListOnly: PushSecretStore, @unchecked Sendable {
            func get(_ account: String) -> String? { nil }
            func set(_ value: String, account: String) -> Bool { true }
            func delete(_ account: String) {}
            func listAccounts(withPrefix prefix: String) -> [String]? { ["push_account_a1"] }
        }
        XCTAssertEqual(PushState(store: ListOnly()).lookup(pushKey: "k1"), .unreadable)
    }

    func testRemoveRefDropsCursorToo() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref("a1", key: "k1"))
        state.setCursor("123", accountID: "a1")
        state.setRef(ref("a2", key: "k2"))
        state.setCursor("456", accountID: "a2")
        XCTAssertEqual(state.cursor(accountID: "a1"), "123")
        state.removeRef(accountID: "a1")
        XCTAssertNil(state.ref(accountID: "a1"))
        XCTAssertNil(state.cursor(accountID: "a1"))
        XCTAssertEqual(state.cursor(accountID: "a2"), "456")
        XCTAssertEqual(store.allNames, ["push_account_a2", "push_cursor_a2", "push_keyindex"])
    }

    func testDeviceIdIsStable() {
        let store = InMemoryPushStore()
        let first = PushState(store: store).deviceId()
        let second = PushState(store: store).deviceId()
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second)
        XCTAssertNotNil(UUID(uuidString: first ?? ""))
        XCTAssertEqual(store.get("push_device_id"), first)
    }

    /// An id that cannot be kept is no id: a fresh one per call would leave the relay a row per call.
    func testDeviceIdIsNilWhenTheStoreRefusesWrites() {
        let store = InMemoryPushStore()
        store.failsWrites = true
        let state = PushState(store: store)
        XCTAssertNil(state.deviceId())
        XCTAssertNil(state.deviceId())
    }

    /// A locked Mac refuses the read; that is not "no id". Minting one would overwrite this Mac's id
    /// (if the write got through) and leave the relay a second row for the same Mac.
    func testDeviceIdIsNilAndUntouchedWhenTheReadFails() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        let id = state.deviceId()
        store.failsReads = true
        XCTAssertNil(state.deviceId())
        store.failsReads = false
        XCTAssertEqual(state.deviceId(), id)
    }

    func testCursorOnlyMovesForward() {
        let state = PushState(store: InMemoryPushStore())
        state.setCursor("500", accountID: "a1")
        state.setCursor("400", accountID: "a1")
        XCTAssertEqual(state.cursor(accountID: "a1"), "500")
        state.setCursor("900", accountID: "a1")
        XCTAssertEqual(state.cursor(accountID: "a1"), "900")
        // Numeric, not lexical: "1000" is past "900".
        state.setCursor("1000", accountID: "a1")
        XCTAssertEqual(state.cursor(accountID: "a1"), "1000")
    }

    func testAnUnparseableCursorCountsAsAbsent() {
        let store = InMemoryPushStore()
        store.set("garbage", account: "push_cursor_a1")
        let state = PushState(store: store)
        state.setCursor("400", accountID: "a1")
        XCTAssertEqual(state.cursor(accountID: "a1"), "400")
    }

    func testMigrateFromDefaultsKeepsDeviceIdAndKeys() {
        defaults.set("d1", forKey: "push.deviceId")
        defaults.set("k1", forKey: "push.key.a1")
        defaults.set(true, forKey: "push.enabled.a1")
        let state = PushState(store: InMemoryPushStore())
        state.migrateFromDefaults(defaults, legacyAccountID: "legacy", inboxOnly: { $0 != "a1" })
        XCTAssertEqual(state.deviceId(), "d1")
        XCTAssertEqual(state.ref(pushKey: "k1")?.accountID, "a1")
        XCTAssertEqual(state.ref(pushKey: "k1")?.legacyAccountID, "legacy")
        XCTAssertEqual(state.ref(pushKey: "k1")?.inboxOnly, false)
        XCTAssertNil(defaults.object(forKey: "push.deviceId"))
        XCTAssertNil(defaults.object(forKey: "push.key.a1"))
        // A setting, not state: it stays.
        XCTAssertEqual(defaults.bool(forKey: "push.enabled.a1"), true)
    }

    func testMigrateKeepsDefaultsWhenTheStoreRefusesWrites() {
        defaults.set("d1", forKey: "push.deviceId")
        defaults.set("k1", forKey: "push.key.a1")
        let store = InMemoryPushStore()
        store.failsWrites = true
        PushState(store: store).migrateFromDefaults(defaults, legacyAccountID: "legacy", inboxOnly: { _ in true })
        XCTAssertEqual(defaults.string(forKey: "push.deviceId"), "d1")
        XCTAssertEqual(defaults.string(forKey: "push.key.a1"), "k1")
    }

    /// The relay's rows were made under step 1's id, so that one wins over any id made since.
    func testMigrateKeepsStepOnesDeviceIdOverANewerOne() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        _ = state.deviceId()
        defaults.set("d1", forKey: "push.deviceId")
        state.migrateFromDefaults(defaults, legacyAccountID: "legacy", inboxOnly: { _ in true })
        XCTAssertEqual(state.deviceId(), "d1")
        XCTAssertNil(defaults.object(forKey: "push.deviceId"))
    }

    func testMigrateWithNothingLeftChangesNothing() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref("a1", key: "k1"))
        state.migrateFromDefaults(defaults, legacyAccountID: "legacy", inboxOnly: { _ in false })
        XCTAssertEqual(state.ref(accountID: "a1"), ref("a1", key: "k1"))
        XCTAssertEqual(store.allNames, ["push_account_a1", "push_keyindex"])
    }

    // MARK: GRE-284 step 3 values

    func testHeartbeatFreshWithinTheWindow() {
        let state = PushState(store: InMemoryPushStore())
        let t = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(state.setAppRunning(at: t))
        XCTAssertTrue(state.appRunning(now: t.addingTimeInterval(179), within: PushState.appRunningWindow))
        XCTAssertFalse(state.appRunning(now: t.addingTimeInterval(181), within: PushState.appRunningWindow))
        XCTAssertEqual(PushState.appRunningWindow, 180)
    }

    func testClearedHeartbeatIsNotRunning() {
        let state = PushState(store: InMemoryPushStore())
        let t = Date(timeIntervalSince1970: 1_000_000)
        state.setAppRunning(at: t)
        state.clearAppRunning()
        XCTAssertFalse(state.appRunning(now: t, within: 180))
    }

    func testGarbledHeartbeatIsNotRunning() {
        let store = InMemoryPushStore()
        store.set("not a number", account: "push_app_heartbeat")
        XCTAssertFalse(PushState(store: store).appRunning(now: Date(), within: 180))
    }

    /// A beat dated in the future (the clock moved back) is not proof the app runs: more than 60 s
    /// ahead counts as not running.
    func testAFutureDatedHeartbeatIsNotRunning() {
        let state = PushState(store: InMemoryPushStore())
        let t = Date(timeIntervalSince1970: 1_000_000)
        state.setAppRunning(at: t.addingTimeInterval(61))
        XCTAssertFalse(state.appRunning(now: t, within: PushState.appRunningWindow))
        state.setAppRunning(at: t.addingTimeInterval(60))
        XCTAssertTrue(state.appRunning(now: t, within: PushState.appRunningWindow), "small skew still counts")
        XCTAssertEqual(PushState.futureSkew, 60)
    }

    /// `heartbeat()` tells a missing beat from a present one, whatever its age.
    func testHeartbeatReaderTellsAbsentFromPresent() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        let t = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertNil(state.heartbeat())
        state.setAppRunning(at: t)
        XCTAssertEqual(state.heartbeat(), t)
        state.clearAppRunning()
        XCTAssertNil(state.heartbeat())
        store.set("not a number", account: "push_app_heartbeat")
        XCTAssertNil(state.heartbeat())
    }

    /// The R6 reader: present, at most 12 h old and not more than 60 s ahead.
    func testAppAliveIsBoundedToTwelveHoursAndRejectsTheFuture() {
        let state = PushState(store: InMemoryPushStore())
        let t = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(state.appAlive(now: t), "absent")
        state.setAppRunning(at: t)
        XCTAssertTrue(state.appAlive(now: t.addingTimeInterval(PushState.appAliveWindow)))
        XCTAssertFalse(state.appAlive(now: t.addingTimeInterval(PushState.appAliveWindow + 1)))
        XCTAssertFalse(state.appAlive(now: t.addingTimeInterval(-61)), "future-dated")
        XCTAssertTrue(state.appAlive(now: t.addingTimeInterval(-60)))
        XCTAssertEqual(PushState.appAliveWindow, 12 * 60 * 60)
    }

    func testPausedRoundTrips() {
        let state = PushState(store: InMemoryPushStore())
        XCTAssertTrue(state.setPaused(["a1", "a2"]))
        XCTAssertEqual(state.paused(), ["a1", "a2"])
        XCTAssertTrue(state.setPaused([]))
        XCTAssertEqual(state.paused(), [])
    }

    func testMissingPausedIsEmpty() {
        let store = InMemoryPushStore()
        XCTAssertEqual(PushState(store: store).paused(), [])
        store.set("{broken", account: "push_paused")
        XCTAssertEqual(PushState(store: store).paused(), [])
    }

    func testBanneredKeepsTheNewestFifty() {
        let state = PushState(store: InMemoryPushStore())
        let first = (0..<30).map { "m\($0)" }, second = (30..<60).map { "m\($0)" }
        state.addBannered(first, accountID: "a1")
        state.addBannered(second, accountID: "a1")
        let kept = state.bannered(accountID: "a1")
        XCTAssertEqual(kept.count, PushState.banneredLimit)
        XCTAssertEqual(kept, (10..<60).map { "m\($0)" })
        XCTAssertEqual(state.bannered(accountID: "a2"), [])
    }

    func testBanneredIgnoresRepeats() {
        let state = PushState(store: InMemoryPushStore())
        state.addBannered(["x", "y"], accountID: "a1")
        state.addBannered(["y", "z", "z"], accountID: "a1")
        XCTAssertEqual(state.bannered(accountID: "a1"), ["x", "y", "z"])
    }

    func testRemoveRefForgetsBannered() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(ref("a1", key: "k1"))
        state.addBannered(["x"], accountID: "a1")
        state.addBannered(["y"], accountID: "a2")
        state.removeRef(accountID: "a1")
        XCTAssertEqual(state.bannered(accountID: "a1"), [])
        XCTAssertEqual(state.bannered(accountID: "a2"), ["y"])
    }
}

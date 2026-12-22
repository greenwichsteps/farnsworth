import XCTest
import MailStore
@testable import FarnsworthUI

/// GRE-284 Task 11: which accounts this Mac registers with the push relay, and the Gmail watch each
/// registration arms. The relay is the real `PushRelayClient` over a fake transport, so the wire
/// format is what the tests read.
final class PushRegistrarTests: XCTestCase {
    private static let topic = "projects/farnsworth-steps/topics/gmail-push"
    private static let identity = Set(AccountServices.identityScopes)

    /// Everything the fakes saw, and what they answer.
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(path: String, body: [String: String])] = []
        private var _watches: [(account: String, topic: String, labels: [String])] = []
        private var _stops: [String] = []
        private var _idTokenAsks: [String] = []
        var accounts: [PushRegistrar.Account] = []
        var settings: [String: NotificationSetting] = [:]
        var registerStatus = 200
        /// Task 13: the app's answer to "does the relay require an entitlement and this Mac has none".
        var blocked = false
        var unregisterStatus = 200
        var registerLabels = #"["INBOX"]"#
        var last = true
        var failingIdToken: Set<String> = []
        /// The history id each watch answers; nil makes the watch throw.
        var watchHistoryId: String? = "777"
        var watchExpiry: Int64? = 1_800_000_000_000
        /// When set, every `/register` waits here until the test opens it.
        var registerGate: Gate?

        func record(_ path: String, _ body: [String: String]) { lock.withLock { _calls.append((path, body)) } }
        func recordWatch(_ a: String, _ t: String, _ l: [String]) { lock.withLock { _watches.append((a, t, l)) } }
        func recordStop(_ a: String) { lock.withLock { _stops.append(a) } }
        func recordIdToken(_ a: String) { lock.withLock { _idTokenAsks.append(a) } }
        var calls: [(path: String, body: [String: String])] { lock.withLock { _calls } }
        var watches: [(account: String, topic: String, labels: [String])] { lock.withLock { _watches } }
        var stops: [String] { lock.withLock { _stops } }
        var idTokenAsks: [String] { lock.withLock { _idTokenAsks } }
        func paths(_ p: String) -> [[String: String]] { calls.filter { $0.path == p }.map(\.body) }
    }

    /// A one-shot latch: `wait()` suspends until `open()`.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private(set) var arrivals = 0
        func wait() async {
            await withCheckedContinuation { c in
                let resumeNow: Bool = lock.withLock {
                    arrivals += 1
                    if isOpen { return true }
                    waiters.append(c); return false
                }
                if resumeNow { c.resume() }
            }
        }
        func open() {
            let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
                isOpen = true; defer { waiters = [] }; return waiters
            }
            pending.forEach { $0.resume() }
        }
        var arrived: Int { lock.withLock { arrivals } }
    }

    private struct Refused: Error {}

    private var defaults: UserDefaults!
    private var suite: String!
    private var store: InMemoryPushStore!
    private var state: PushState { PushState(store: store) }

    override func setUp() {
        suite = "PushRegistrarTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        store = InMemoryPushStore()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func relay(_ world: World) -> PushRelayClient {
        PushRelayClient { request in
            let path = request.url!.lastPathComponent
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: String] ?? [:]
            world.record(path, body)
            var status = 200
            var reply = "{}"
            switch path {
            case "register":
                if let gate = world.registerGate { await gate.wait() }
                status = world.registerStatus
                reply = #"{"pushKey":"KEY123456789","labelIds":\#(world.registerLabels)}"#
            case "unregister":
                status = world.unregisterStatus
                reply = #"{"last":\#(world.last)}"#
            default: status = 404
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(reply.utf8), response)
        }
    }

    private func registrar(_ world: World, token: @escaping @Sendable () async -> String = { "abcd" },
                           tokenTimeout: Duration = .seconds(5)) -> PushRegistrar {
        let deps = PushRegistrar.Deps(
            accounts: { world.accounts },
            setting: { world.settings[$0] ?? .inbox },
            idToken: { id in
                world.recordIdToken(id)
                if world.failingIdToken.contains(id) { throw Refused() }
                return "idtok-\(id)"
            },
            watch: { id, topic, labels in
                world.recordWatch(id, topic, labels)
                guard let historyId = world.watchHistoryId else { throw Refused() }
                return (historyId, world.watchExpiry)
            },
            stopWatch: { id in world.recordStop(id) },
            apnsToken: token,
            environment: .development,
            blockedByEntitlement: { world.blocked })
        // A fresh instance over the same suite: UserDefaults is not Sendable, so the actor gets its own.
        return PushRegistrar(relay: relay(world), defaults: UserDefaults(suiteName: suite)!, state: state,
                             legacyAccountID: "legacy", deps: deps, tokenTimeout: tokenTimeout)
    }

    private func account(_ id: String, scopes: Set<String> = identity) -> PushRegistrar.Account {
        PushRegistrar.Account(id: id, address: "\(id)@example.com", grantedScopes: scopes)
    }

    private func storedRef(_ id: String, key: String) -> PushAccountRef {
        PushAccountRef(accountID: id, legacyAccountID: "legacy", pushKey: key, inboxOnly: true)
    }

    private func enable(_ id: String) { defaults.set(true, forKey: "push.enabled.\(id)") }

    // MARK: registering

    func testEnabledInboxAccountRegistersInboxAndWatchesInbox() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        await registrar(world).refreshAll()

        let registers = world.paths("register")
        XCTAssertEqual(registers.count, 1)
        XCTAssertEqual(registers.first?["mode"], "inbox")
        XCTAssertEqual(registers.first?["address"], "a@example.com")
        XCTAssertEqual(registers.first?["apnsToken"], "abcd")
        XCTAssertEqual(registers.first?["environment"], "development")
        XCTAssertEqual(state.ref(accountID: "a")?.pushKey, "KEY123456789")
        XCTAssertEqual(world.watches.count, 1)
        XCTAssertEqual(world.watches.first?.account, "a")
        XCTAssertEqual(world.watches.first?.topic, Self.topic)
        XCTAssertEqual(world.watches.first?.labels, ["INBOX"])
    }

    /// Review 5-notifications-relay #2: the ref the extension reads carries the tabs the account's
    /// Categorized Inbox splits out, so "Inbox only" skips them while the app is closed.
    func testTheRefCarriesTheTabsSplitOutOfTheInbox() async {
        let world = World()
        world.accounts = [PushRegistrar.Account(id: "a", address: "a@example.com", grantedScopes: Self.identity,
                                                hiddenFromInbox: ["CATEGORY_PROMOTIONS"])]
        enable("a")
        await registrar(world).refreshAll()
        XCTAssertEqual(state.ref(accountID: "a")?.hiddenFromInbox, ["CATEGORY_PROMOTIONS"])
    }

    func testAllMailRegistersModeAll() async {
        let world = World()
        world.accounts = [account("a")]
        world.settings["a"] = .allMail
        world.registerLabels = "[]"
        enable("a")
        await registrar(world).refreshAll()
        XCTAssertEqual(world.paths("register").first?["mode"], "all")
    }

    func testRelayAnsweringNoLabelsMakesTheWatchUnfiltered() async {
        let world = World()
        world.accounts = [account("a")]
        world.registerLabels = "[]"
        enable("a")
        await registrar(world).refreshAll()
        XCTAssertEqual(world.paths("register").first?["mode"], "inbox")
        XCTAssertEqual(world.watches.map(\.labels), [[]])
    }

    func testDeviceIdIsMadeOnceAndReused() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.refreshAll()
        await r.refreshAll()
        let ids = world.paths("register").compactMap { $0["deviceId"] }
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 1)
        XCTAssertEqual(store.get("push_device_id"), ids.first)
        XCTAssertNil(defaults.object(forKey: "push.deviceId"), "the device id is no longer kept in defaults")
        XCTAssertNotNil(UUID(uuidString: ids.first ?? ""))
    }

    // MARK: skipping

    func testUnsetSwitchRegisters() async {
        let world = World()
        world.accounts = [account("a")]
        XCTAssertNil(defaults.object(forKey: "push.enabled.a"))
        await registrar(world).refreshAll()
        XCTAssertEqual(world.paths("register").count, 1, "on by default")
        XCTAssertEqual(world.watches.count, 1)
    }

    func testSwitchOffStillSkips() async {
        let world = World()
        world.accounts = [account("a")]
        defaults.set(false, forKey: "push.enabled.a")
        await registrar(world).refreshAll()
        XCTAssertTrue(world.calls.isEmpty)
        XCTAssertTrue(world.idTokenAsks.isEmpty)
        XCTAssertTrue(world.watches.isEmpty)
    }

    func testEveryRefreshRearmsTheWatch() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.refreshAll()
        await r.refreshAll()
        XCTAssertEqual(world.watches.count, 2, "each refresh asks Gmail to watch again")
    }

    func testAccountWithoutIdentityScopesMakesNoCalls() async {
        let world = World()
        world.accounts = [account("a", scopes: ["https://www.googleapis.com/auth/gmail.modify"])]
        enable("a")
        await registrar(world).refreshAll()
        XCTAssertTrue(world.calls.isEmpty)
        XCTAssertTrue(world.idTokenAsks.isEmpty, "no trip to Google's token endpoint either")
        XCTAssertTrue(world.watches.isEmpty)
    }

    /// An account on its own Google client (`app/own-client-design.md`) cannot register: the relay
    /// checks an ID token issued to OUR client. It is skipped with no call at all, while an account
    /// on ours in the same refresh still registers.
    func testAnAccountOnItsOwnClientMakesNoCallsWhileAnotherRegisters() async {
        let world = World()
        world.accounts = [
            PushRegistrar.Account(id: "own", address: "own@example.com", grantedScopes: Self.identity,
                                  usesOwnClient: true),
            account("ours"),
        ]
        enable("own"); enable("ours")
        await registrar(world).refreshAll()
        XCTAssertFalse(world.idTokenAsks.contains("own"), "no trip to Google for an ID token the relay would refuse")
        XCTAssertTrue(world.idTokenAsks.contains("ours"))
        XCTAssertEqual(world.watches.count, 1)
    }

    /// Live, 2026-12-08: moving an account to its personal project unregistered it, and the refresh
    /// that removal set off registered it again while Google's page was still open (the account was
    /// still on our client). A held account is left alone by every refresh until it is released.
    func testAHeldAccountIsLeftAloneUntilReleased() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.hold(accountID: "a")
        await r.refreshAll()
        XCTAssertTrue(world.idTokenAsks.isEmpty)
        XCTAssertTrue(world.watches.isEmpty)
        await r.release(accountID: "a")
        await r.refreshAll()
        XCTAssertEqual(world.watches.count, 1, "released, it registers as before")
    }

    // MARK: entitlement (Task 13)

    /// The relay requires an entitlement and this Mac has none: no call at all, no trip to Google.
    func testABlockedMacRegistersNothing() async {
        let world = World()
        world.accounts = [account("a")]
        world.blocked = true
        enable("a")
        await registrar(world).refreshAll()
        XCTAssertTrue(world.calls.isEmpty)
        XCTAssertTrue(world.idTokenAsks.isEmpty)
        XCTAssertTrue(world.watches.isEmpty)
    }

    /// Not blocked (entitled, or the relay does not enforce, which the app folds into the same answer)
    /// registers exactly as before: this is what keeps everyone's notifications during the rollout.
    func testAMacThatIsNotBlockedRegistersAsBefore() async {
        let world = World()
        world.accounts = [account("a")]
        world.blocked = false
        enable("a")
        await registrar(world).refreshAll()
        XCTAssertEqual(world.paths("register").count, 1)
        XCTAssertEqual(world.watches.count, 1)
        XCTAssertNotNil(state.ref(accountID: "a"))
    }

    func testABlockedMacUnregistersARegisteredAccountAndStopsItsWatch() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.refreshAll()
        XCTAssertNotNil(state.ref(accountID: "a"))
        world.blocked = true
        await r.refreshAll()
        XCTAssertEqual(world.paths("unregister").count, 1)
        XCTAssertNil(state.ref(accountID: "a"))
        XCTAssertEqual(world.stops, ["a"])
        XCTAssertEqual(world.paths("register").count, 1, "no second registration")
    }

    /// The rule order: off wins over noentitlement (nothing to unregister it for twice), and an account on
    /// its own client is never asked to unregister (its token would be refused).
    func testABlockedMacLeavesAnOwnClientAccountAlone() async {
        let world = World()
        world.accounts = [PushRegistrar.Account(id: "own", address: "own@example.com", grantedScopes: Self.identity,
                                                usesOwnClient: true)]
        world.blocked = true
        enable("own")
        await registrar(world).refreshAll()
        XCTAssertTrue(world.calls.isEmpty)
        XCTAssertTrue(world.idTokenAsks.isEmpty)
    }

    /// The relay enforcing (402) before the app knew: no row, nothing watched, and no retry until the next refresh.
    func testA402FromRegisterIsNoEntitlementWithNoRowAndNoRetry() async {
        let world = World()
        world.accounts = [account("a"), account("b")]
        world.registerStatus = 402
        enable("a"); enable("b")
        let r = registrar(world)
        await r.refreshAll()
        XCTAssertEqual(world.paths("register").count, 2, "one try per account, no retry within the refresh")
        XCTAssertNil(state.ref(accountID: "a"))
        XCTAssertNil(state.ref(accountID: "b"))
        XCTAssertTrue(world.watches.isEmpty)
        world.registerStatus = 200
        await r.refreshAll()
        XCTAssertEqual(world.watches.count, 2, "the next refresh registers once the relay allows it")
    }

    func testSettingNoneRegistersNothing() async {
        let world = World()
        world.accounts = [account("a")]
        world.settings["a"] = NotificationSetting.none
        enable("a")
        await registrar(world).refreshAll()
        XCTAssertTrue(world.calls.isEmpty)
    }

    // MARK: unregistering

    func testSwitchingToNoneUnregistersAndStopsTheWatchWhenLast() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.refreshAll()
        world.settings["a"] = NotificationSetting.none
        world.last = true
        await r.refreshAll()
        let unregisters = world.paths("unregister")
        XCTAssertEqual(unregisters.count, 1)
        XCTAssertEqual(unregisters.first?["address"], "a@example.com")
        XCTAssertNil(state.ref(accountID: "a"))
        XCTAssertEqual(world.stops, ["a"])
        // Unregistered once: a later refresh has no key, so it calls nothing.
        await r.refreshAll()
        XCTAssertEqual(world.paths("unregister").count, 1)
    }

    func testSwitchingToNoneKeepsTheWatchWhenAnotherMacStillWantsIt() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.refreshAll()
        world.settings["a"] = NotificationSetting.none
        world.last = false
        await r.refreshAll()
        XCTAssertEqual(world.paths("unregister").count, 1)
        XCTAssertNil(state.ref(accountID: "a"))
        XCTAssertTrue(world.stops.isEmpty)
    }

    func testTurningTheSwitchOffUnregisters() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.refreshAll()
        defaults.set(false, forKey: "push.enabled.a")
        await r.refreshAll()
        XCTAssertEqual(world.paths("unregister").count, 1)
        XCTAssertNil(state.ref(accountID: "a"))
    }

    func testRemoveUnregistersStopsAndForgetsTheKeys() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.refreshAll()
        await r.remove(accountID: "a")
        XCTAssertEqual(world.paths("unregister").count, 1)
        XCTAssertEqual(world.stops, ["a"])
        XCTAssertNil(state.ref(accountID: "a"))
        XCTAssertNil(defaults.object(forKey: "push.enabled.a"))
    }

    func testRemoveOfAnUnregisteredAccountCallsNothing() async {
        let world = World()
        world.accounts = [account("a")]
        await registrar(world).remove(accountID: "a")
        XCTAssertTrue(world.calls.isEmpty)
        XCTAssertTrue(world.idTokenAsks.isEmpty)
    }

    // MARK: failures

    func testRelay503KeepsTheStoredKeyAndTheNextRefreshRetries() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        state.setRef(storedRef("a", key: "OLDKEY"))
        world.registerStatus = 503
        let r = registrar(world)
        await r.refreshAll()   // must not throw (it cannot), must not hang
        XCTAssertEqual(state.ref(accountID: "a")?.pushKey, "OLDKEY")
        XCTAssertTrue(world.watches.isEmpty)

        world.registerStatus = 200
        await r.refreshAll()
        XCTAssertEqual(world.paths("register").count, 2)
        XCTAssertEqual(state.ref(accountID: "a")?.pushKey, "KEY123456789")
        XCTAssertEqual(world.watches.count, 1)
    }

    func testOneAccountFailingStillRegistersTheOther() async {
        let world = World()
        world.accounts = [account("a"), account("b")]
        world.failingIdToken = ["a"]
        enable("a"); enable("b")
        await registrar(world).refreshAll()
        XCTAssertEqual(world.paths("register").map { $0["address"] }, ["b@example.com"])
        XCTAssertNil(state.ref(accountID: "a"))
        XCTAssertEqual(state.ref(accountID: "b")?.pushKey, "KEY123456789")
        XCTAssertEqual(world.watches.map(\.account), ["b"])
    }

    func testNoApnsTokenInTimeSkipsWithoutCallingTheRelay() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let never: @Sendable () async -> String = {
            await withCheckedContinuation { (_: CheckedContinuation<String, Never>) in }
        }
        let started = ContinuousClock.now
        await registrar(world, token: never, tokenTimeout: .milliseconds(100)).refreshAll()
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
        XCTAssertTrue(world.calls.isEmpty)
        XCTAssertTrue(world.watches.isEmpty)
        XCTAssertNil(state.ref(accountID: "a"))
    }

    func testTimedOutRunsShareOneWaitForTheApnsToken() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let asks = Gate()   // counts calls to the token source; never opened
        let never: @Sendable () async -> String = {
            await asks.wait()
            return "late"
        }
        let r = registrar(world, token: never, tokenTimeout: .milliseconds(50))
        await r.refreshAll()
        await r.refreshAll()
        XCTAssertEqual(asks.arrived, 1, "one wait on the token source, however many runs time out")
        XCTAssertTrue(world.calls.isEmpty)
    }

    func testTheSharedTokenWaitServesALaterRunOnceItAnswers() async throws {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let gate = Gate()
        let late: @Sendable () async -> String = {
            await gate.wait()
            return "beef"
        }
        let r = registrar(world, token: late, tokenTimeout: .milliseconds(50))
        await r.refreshAll()
        XCTAssertTrue(world.calls.isEmpty)
        gate.open()
        // The shared wait's answer lands on the registrar (up to 10 s; a fixed 50 ms was a guess).
        for _ in 0..<1000 where await r.isWaitingForToken { try await Task.sleep(for: .milliseconds(10)) }
        await r.refreshAll()
        XCTAssertEqual(world.paths("register").first?["apnsToken"], "beef")
        // Once answered, a run asks the source afresh (it answers at once when the token is known).
        XCTAssertEqual(gate.arrived, 2)
    }

    func testUnregister503KeepsTheKeyAndTheNextRefreshRetries() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.refreshAll()
        world.settings["a"] = NotificationSetting.none
        world.unregisterStatus = 503
        await r.refreshAll()
        XCTAssertEqual(world.paths("unregister").count, 1)
        XCTAssertEqual(state.ref(accountID: "a")?.pushKey, "KEY123456789")
        XCTAssertTrue(world.stops.isEmpty)

        world.unregisterStatus = 200
        await r.refreshAll()
        XCTAssertEqual(world.paths("unregister").count, 2)
        XCTAssertNil(state.ref(accountID: "a"))
        XCTAssertEqual(world.stops, ["a"])
    }

    func testIdentityScopeSkipWithAStoredKeyMakesNoNetworkCalls() async {
        let world = World()
        world.accounts = [account("a", scopes: ["https://www.googleapis.com/auth/gmail.modify"])]
        enable("a")
        state.setRef(storedRef("a", key: "OLDKEY"))
        await registrar(world).refreshAll()
        XCTAssertTrue(world.calls.isEmpty)
        XCTAssertTrue(world.idTokenAsks.isEmpty)
        XCTAssertTrue(world.watches.isEmpty)
        XCTAssertTrue(world.stops.isEmpty)
        XCTAssertEqual(state.ref(accountID: "a")?.pushKey, "OLDKEY")
    }

    // MARK: the extension's state (step 2)

    func testRegisterWritesRefAndSeedsCursorFromWatch() async {
        let world = World()
        world.accounts = [account("a"), account("b")]
        world.settings["b"] = .allMail
        world.registerLabels = "[]"
        enable("a"); enable("b")
        await registrar(world).refreshAll()
        XCTAssertEqual(state.ref(accountID: "a"),
                       PushAccountRef(accountID: "a", legacyAccountID: "legacy", pushKey: "KEY123456789", inboxOnly: true))
        XCTAssertEqual(state.ref(accountID: "b")?.inboxOnly, false)
        XCTAssertEqual(state.cursor(accountID: "a"), "777")
        XCTAssertEqual(state.cursor(accountID: "b"), "777")
    }

    /// Founder, 2026-12-17: the extension renews the watch while the app is closed, so registering must
    /// leave it what it needs: when the watch lapses and the labels it was armed with.
    func testRegisteringRecordsTheWatchForTheExtensionToRenew() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        await registrar(world).refreshAll()
        let armedWith = world.watches.first?.2 ?? ["?"]
        XCTAssertEqual(state.watch(accountID: "a"), PushWatch(expiresAt: 1_800_000_000_000, labelIds: armedWith))
        await registrar(world).remove(accountID: "a")
        XCTAssertNil(state.watch(accountID: "a"), "a removed account's watch record stayed")
    }

    func testAFailedWatchSeedsNoCursor() async {
        let world = World()
        world.accounts = [account("a")]
        world.watchHistoryId = nil
        enable("a")
        await registrar(world).refreshAll()
        XCTAssertEqual(state.ref(accountID: "a")?.pushKey, "KEY123456789")
        XCTAssertNil(state.cursor(accountID: "a"))
    }

    func testUnregisterRemovesRefAndCursor() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.refreshAll()
        XCTAssertEqual(state.cursor(accountID: "a"), "777")
        world.settings["a"] = NotificationSetting.none
        await r.refreshAll()
        XCTAssertNil(state.ref(accountID: "a"))
        XCTAssertNil(state.cursor(accountID: "a"))
    }

    func testRemovedAccountForgetsRef() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let r = registrar(world)
        await r.refreshAll()
        world.unregisterStatus = 503   // the relay cannot be reached: the ref goes anyway
        await r.remove(accountID: "a")
        XCTAssertEqual(world.paths("unregister").count, 1)
        XCTAssertNil(state.ref(accountID: "a"))
        XCTAssertNil(state.cursor(accountID: "a"))
        XCTAssertNil(defaults.object(forKey: "push.enabled.a"))
    }

    func testFirstRefreshMigratesStepOnesDefaults() async {
        let world = World()
        world.accounts = [account("a")]
        world.settings["a"] = .allMail
        world.registerStatus = 503   // the migration does not depend on the relay
        enable("a")
        defaults.set("d1", forKey: "push.deviceId")
        defaults.set("OLDKEY", forKey: "push.key.a")
        await registrar(world).refreshAll()
        XCTAssertEqual(state.ref(accountID: "a"),
                       PushAccountRef(accountID: "a", legacyAccountID: "legacy", pushKey: "OLDKEY", inboxOnly: false))
        XCTAssertNil(defaults.object(forKey: "push.key.a"))
        XCTAssertNil(defaults.object(forKey: "push.deviceId"))
        XCTAssertEqual(world.paths("register").first?["deviceId"], "d1", "the relay keeps one row per Mac")
    }

    func testNoStorableDeviceIdMakesNoRelayCall() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        store.failsWrites = true
        let r = registrar(world)
        await r.refreshAll()
        await r.refreshAll()
        XCTAssertTrue(world.calls.isEmpty)
        XCTAssertTrue(world.watches.isEmpty)
    }

    func testNoStorableDeviceIdMakesNoUnregisterEither() async {
        let world = World()
        world.accounts = [account("a")]
        world.settings["a"] = NotificationSetting.none
        enable("a")
        state.setRef(storedRef("a", key: "OLDKEY"))   // registered, but no device id was ever kept
        store.failsWritesWithPrefix = "push_device_id"
        await registrar(world).refreshAll()
        XCTAssertTrue(world.calls.isEmpty)
        XCTAssertEqual(state.ref(accountID: "a")?.pushKey, "OLDKEY", "kept, so a later refresh retries")
    }

    /// Step 1's id still in defaults (its move failed) is never replaced by a newly made one.
    func testAnUnmovedStepOneDeviceIdIsNeverMintedOver() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        defaults.set("d1", forKey: "push.deviceId")
        store.failsWritesWithPrefix = "push_device_id"
        let r = registrar(world)
        await r.refreshAll()
        XCTAssertTrue(world.calls.isEmpty)
        XCTAssertNil(store.get("push_device_id"))
        // The store recovers: the next refresh moves d1 and registers under it.
        store.failsWritesWithPrefix = nil
        await r.refreshAll()
        XCTAssertEqual(world.paths("register").first?["deviceId"], "d1")
        XCTAssertNil(defaults.object(forKey: "push.deviceId"))
    }

    func testARefThatIsNotStoredArmsNoWatchAndSeedsNoCursor() async {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        store.failsWritesWithPrefix = "push_account_"
        await registrar(world).refreshAll()
        XCTAssertEqual(world.paths("register").count, 1)
        XCTAssertNil(state.ref(accountID: "a"))
        XCTAssertTrue(world.watches.isEmpty)
        XCTAssertNil(state.cursor(accountID: "a"))
    }

    // MARK: concurrency

    func testCallsDuringARunCoalesceIntoOneMoreRun() async throws {
        let world = World()
        world.accounts = [account("a")]
        enable("a")
        let gate = Gate()
        world.registerGate = gate
        let r = registrar(world)

        let first = Task { await r.refreshAll() }
        while gate.arrived < 1 { try await Task.sleep(for: .milliseconds(5)) }
        // Five more while the first run is held at the relay.
        let returned = CallCount()
        let more = (0..<5).map { _ in Task { await r.refreshAll(); returned.add() } }
        while await !r.isRefreshQueued { try await Task.sleep(for: .milliseconds(5)) }
        // One of the five queued; the other four return at once. Every call is in before the gate opens.
        for _ in 0..<1000 where returned.count < 4 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(returned.count, 4, "the calls during a run did not all coalesce")
        gate.open()
        await first.value
        for task in more { await task.value }

        XCTAssertEqual(world.paths("register").count, 2, "one run, then exactly one more")
    }
}

/// Counts calls from any thread.
private final class CallCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
}

import XCTest
import CryptoKit
@testable import FarnsworthUI

/// Subscription plan, Task 10: the model over a fake relay (the client's transport), a fake Keychain item and a
/// test signing key. The app target's wiring (URL scheme, delegate, launch and daily refresh) is checked live.
@MainActor
final class SubscriptionModelTests: XCTestCase {
    private let key = Curve25519.Signing.PrivateKey()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "SubscriptionModelTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    // MARK: Fakes

    private final class FakeStore: TokenStore, @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        init(_ token: String? = nil) { value = token }
        var token: String? { lock.withLock { value } }
        func load() -> String? { lock.withLock { value } }
        func save(_ token: String?) { lock.withLock { value = token } }
    }

    /// The relay: each path answers from its queue (status, body), or throws when the queue holds nil.
    private final class Relay: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: [(Int, String)?]] = [:]
        private(set) var requests: [(path: String, body: [String: String])] = []

        func answer(_ path: String, _ status: Int, _ body: String) {
            lock.withLock { answers[path, default: []].append((status, body)) }
        }
        func answer(_ path: String, _ body: String) { answer(path, 200, body) }
        func fail(_ path: String) { lock.withLock { answers[path, default: []].append(nil) } }
        var paths: [String] { lock.withLock { requests.map(\.path) } }
        func body(_ i: Int) -> [String: String] { lock.withLock { requests[i].body } }

        /// A held path takes its request (and its queued answer) at once but answers only on `release`.
        private var held: Set<String> = []
        private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
        func hold(_ path: String) { lock.withLock { _ = held.insert(path) } }
        func release(_ path: String) {
            let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                held.remove(path)
                return waiting.removeValue(forKey: path)
            }
            waiter?.resume()
        }

        func transport(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let path = String(request.url!.path.dropFirst("/entitlement/".count))
            let answer = Result { try self.answer(request) }
            if lock.withLock({ held.contains(path) }) {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    let now = lock.withLock { () -> Bool in
                        guard held.contains(path) else { return true }
                        waiting[path] = c
                        return false
                    }
                    if now { c.resume() }
                }
            }
            return try answer.get()
        }

        private func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
            let path = String(request.url!.path.dropFirst("/entitlement/".count))
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String]) ?? [:]
            let next: (Int, String)?? = lock.withLock {
                requests.append((path, body))
                guard var queue = answers[path], !queue.isEmpty else { return .none }
                let first = queue.removeFirst()
                answers[path] = queue
                return .some(first)
            }
            guard case .some(let answer) = next, let (status, text) = answer else { throw URLError(.notConnectedToInternet) }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(text.utf8), response)
        }
    }

    private func b64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func token(_ kind: String = "subscription", deviceId: String = "dev-1", through: Date) throws -> String {
        let json = "{\"kind\":\"\(kind)\",\"deviceId\":\"\(deviceId)\",\"through\":\(Int(through.timeIntervalSince1970 * 1000)),\"issued\":1}"
        let input = "v1." + b64url(Data(json.utf8))
        return input + "." + b64url(try key.signature(for: Data(input.utf8)))
    }

    private func reply(_ state: String, token: String? = nil, trialUsed: Bool = false, macs: String? = nil,
                       required: Bool? = nil, offer: Bool? = nil, paidThrough: Date? = nil) -> String {
        var parts = ["\"state\":\"\(state)\"", "\"trialUsed\":\(trialUsed)"]
        if let required { parts.append("\"required\":\(required)") }
        if let offer { parts.append("\"offer\":\(offer)") }
        if let paidThrough { parts.append("\"paidThrough\":\(Int(paidThrough.timeIntervalSince1970 * 1000))") }
        if let token { parts.append("\"entitlement\":\"\(token)\"") }
        if let macs { parts.append("\"macs\":\(macs)") }
        return "{" + parts.joined(separator: ",") + "}"
    }

    private final class Reads: @unchecked Sendable {
        var count = 0
    }

    /// The model's clock for the refresh at `through`: records each wait and returns only on `wake()`.
    private final class Sleeper: @unchecked Sendable {
        private let lock = NSLock()
        private var waits: [TimeInterval] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []
        var requests: [TimeInterval] { lock.withLock { waits } }
        func sleep(_ seconds: TimeInterval) async throws {
            await withCheckedContinuation { c in
                lock.withLock {
                    waits.append(seconds)
                    waiting.append(c)
                }
            }
        }
        func wake() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                defer { waiting = [] }
                return waiting
            }
            all.forEach { $0.resume() }
        }
    }

    private func model(_ relay: Relay, store: FakeStore = FakeStore(), deviceId: String? = "dev-1",
                       reads: Reads = Reads(), sleeper: Sleeper = Sleeper(),
                       navigation: SettingsNavigation = SettingsNavigation()) -> SubscriptionModel {
        let client = EntitlementClient(base: URL(string: "https://relay.example")!) { try await relay.transport($0) }
        let now = self.now
        return SubscriptionModel(client: client, store: store, deviceId: { reads.count += 1; return deviceId },
                                 model: "Mac16,12",
                                 now: { now }, defaults: defaults, publicKey: key.publicKey,
                                 sleep: { try await sleeper.sleep($0) }, navigation: navigation)
    }

    private let validToken = String(repeating: "A", count: 42) + "_"
    private let macsJSON = #"[{"id":"h1","model":"MacBook Air","lastSeen":1700000000000},{"id":"h2","model":"Mac mini","lastSeen":1700000000000}]"#

    // MARK: Launch

    func testLaunchWithAStoredValidTokenShowsItsStateBeforeAnyNetwork() throws {
        let relay = Relay()
        let through = now.addingTimeInterval(30 * day)
        let m = model(relay, store: FakeStore(try token(through: through)))
        XCTAssertEqual(m.state, .subscribed(through: through))
        XCTAssertTrue(m.isEntitled)
        XCTAssertEqual(relay.paths, [])
    }

    func testAStoredTokenForAnotherMacIsNone() throws {
        let m = model(Relay(), store: FakeStore(try token(deviceId: "dev-2", through: now.addingTimeInterval(30 * day))))
        XCTAssertEqual(m.state, .none(trialUsed: false))
        XCTAssertFalse(m.isEntitled)
    }

    func testTrialUsedIsRememberedAcrossLaunches() async throws {
        let relay = Relay()
        relay.answer("refresh", reply("none", trialUsed: true))
        await model(relay).refresh()
        XCTAssertEqual(model(Relay()).state, .none(trialUsed: true))
    }

    func testThisMacHandleIsTheHandleOfTheDeviceId() {
        XCTAssertEqual(model(Relay()).thisMacHandle, MacEntry.handle(forDeviceId: "dev-1"))
        XCTAssertNil(model(Relay(), deviceId: nil).thisMacHandle)
    }

    func testTheDeviceIdIsReadOnceItHasBeenRead() async {
        let reads = Reads()
        let m = model(Relay(), reads: reads)
        _ = m.thisMacHandle
        _ = m.thisMacHandle
        await m.refresh()
        XCTAssertEqual(reads.count, 1)
    }

    private func until(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    // MARK: Replies arriving out of order

    /// A cold launch from the sign-in email: the launch refresh and the link's claim leave together, and the
    /// refresh's `none` answers last. The claim's subscription must survive it.
    func testALateRefreshCannotUndoAClaim() async throws {
        let relay = Relay()
        let store = FakeStore()
        let t = try token(through: now.addingTimeInterval(365 * day))
        relay.answer("refresh", reply("none"))
        relay.answer("claim", reply("subscribed", token: t))
        relay.hold("refresh")
        let m = model(relay, store: store)
        let refreshing = Task { await m.refresh() }
        try await until { relay.paths.contains("refresh") }
        let handled = await m.open(URL(string: "farnsworth://signin?t=\(validToken)")!)
        XCTAssertTrue(handled)
        relay.release("refresh")
        await refreshing.value
        XCTAssertTrue(m.isEntitled)
        XCTAssertEqual(store.token, t)
    }

    func testALateDailyRefreshCannotUndoAStartedTrial() async throws {
        let relay = Relay()
        let store = FakeStore()
        let t = try token("trial", through: now.addingTimeInterval(14 * day))
        relay.answer("refresh", reply("none"))
        relay.answer("trial", reply("trial", token: t, trialUsed: true))
        relay.hold("refresh")
        let m = model(relay, store: store)
        let refreshing = Task { await m.refresh() }
        try await until { relay.paths.contains("refresh") }
        await m.startTrial()
        relay.release("refresh")
        await refreshing.value
        XCTAssertEqual(m.state, .trial(daysLeft: 14, through: now.addingTimeInterval(14 * day)))
        XCTAssertEqual(store.token, t)
    }

    func testALateFailedRefreshCannotStartTheGraceAfterANewerAnswer() async throws {
        let relay = Relay()
        let through = now.addingTimeInterval(-2 * day)
        relay.fail("refresh")
        relay.answer("claim", reply("subscribed", token: try token(through: through)))
        relay.hold("refresh")
        let m = model(relay)
        let refreshing = Task { await m.refresh() }
        try await until { relay.paths.contains("refresh") }
        await m.enterCode("12345678")
        relay.release("refresh")
        await refreshing.value
        XCTAssertFalse(m.isEntitled, "the claim's answer is newer: its ended entitlement gets no grace")
    }

    /// Final review: a claim answered after a refresh that was issued later (and answered `none` first) is
    /// dropped as stale, but the claim consumed its proof, so the model asks again rather than losing it.
    func testAClaimDroppedAsStaleRefreshesOnceAndEndsSubscribed() async throws {
        let relay = Relay()
        let store = FakeStore()
        let t = try token(through: now.addingTimeInterval(365 * day))
        relay.answer("claim", reply("subscribed", token: t))
        relay.answer("refresh", reply("none"))
        relay.answer("refresh", reply("subscribed", token: t))
        relay.hold("claim")
        let m = model(relay, store: store)
        let claiming = Task { await m.open(URL(string: "farnsworth://signin?t=\(validToken)")!) }
        try await until { relay.paths.contains("claim") }
        await m.refresh()
        XCTAssertFalse(m.isEntitled)
        relay.release("claim")
        _ = await claiming.value
        XCTAssertEqual(relay.paths, ["claim", "refresh", "refresh"])
        XCTAssertTrue(m.isEntitled)
        XCTAssertEqual(store.token, t)
        XCTAssertEqual(m.signInStep, .idle)
    }

    // MARK: Refresh when `through` passes

    /// Final review, renewal gap: an entitlement that runs out while the app runs is refreshed at its `through`
    /// (plus a second), not only at the next daily tick.
    func testAnEntitlementIsRefreshedWhenItsThroughPasses() async throws {
        let relay = Relay()
        let sleeper = Sleeper()
        let renewed = try token(through: now.addingTimeInterval(366 * day))
        relay.answer("refresh", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        relay.answer("refresh", reply("subscribed", token: renewed))
        let m = model(relay, sleeper: sleeper)
        await m.refresh()
        try await until { sleeper.requests.count == 1 }
        XCTAssertEqual(sleeper.requests, [day + 1])
        XCTAssertEqual(relay.paths, ["refresh"])
        sleeper.wake()
        try await until { relay.paths.count == 2 }
        try await until { m.state == .subscribed(through: self.now.addingTimeInterval(366 * day)) }
        try await until { sleeper.requests.count == 2 }
        XCTAssertEqual(sleeper.requests.last, 366 * day + 1)
    }

    /// A `through` already past when it arrives (the relay's clock behind this Mac's) schedules nothing, so the
    /// model cannot refresh in a loop; the daily tick asks again.
    func testAThroughAlreadyPastSchedulesNoRefresh() async throws {
        let relay = Relay()
        let sleeper = Sleeper()
        relay.answer("refresh", reply("subscribed", token: try token(through: now.addingTimeInterval(-1))))
        let m = model(relay, sleeper: sleeper)
        await m.refresh()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sleeper.requests, [])
        XCTAssertEqual(relay.paths, ["refresh"])
        XCTAssertFalse(m.isEntitled)
    }

    // MARK: Refresh

    func testRefreshStoresTheNewToken() async throws {
        let relay = Relay()
        let store = FakeStore()
        let t = try token("trial", through: now.addingTimeInterval(10 * day))
        relay.answer("refresh", reply("trial", token: t, trialUsed: true))
        let m = model(relay, store: store)
        await m.refresh()
        XCTAssertEqual(relay.paths, ["refresh"])
        XCTAssertEqual(relay.body(0), ["deviceId": "dev-1", "model": "Mac16,12"])
        XCTAssertEqual(store.token, t)
        XCTAssertEqual(m.state, .trial(daysLeft: 10, through: now.addingTimeInterval(10 * day)))
    }

    func testARefreshAnsweringNoneClearsTheToken() async throws {
        let relay = Relay()
        let store = FakeStore(try token(through: now.addingTimeInterval(30 * day)))
        relay.answer("refresh", reply("none", trialUsed: true))
        let m = model(relay, store: store)
        await m.refresh()
        XCTAssertNil(store.token)
        XCTAssertEqual(m.state, .none(trialUsed: true))
    }

    // MARK: Whether the relay requires an entitlement (Task 13)

    func testTheRelayRequiresNothingUntilItSaysSo() {
        let m = model(Relay())
        XCTAssertFalse(m.requiresEntitlement)
        XCTAssertFalse(m.blocksClosedNotifications, "no entitlement, but the relay does not enforce: nothing is blocked")
    }

    func testARefreshStoresWhatTheRelayRequiresAndItSurvivesALaunch() async throws {
        let relay = Relay()
        relay.answer("refresh", reply("none", required: true))
        let m = model(relay)
        await m.refresh()
        XCTAssertTrue(m.requiresEntitlement)
        XCTAssertTrue(m.blocksClosedNotifications)
        XCTAssertTrue(model(Relay()).requiresEntitlement, "read back from defaults before any network answer")
        relay.answer("refresh", reply("none"))
        await m.refresh()
        XCTAssertFalse(m.requiresEntitlement, "a reply without the field means the relay stopped enforcing")
        XCTAssertFalse(model(Relay()).requiresEntitlement)
    }

    func testAnEntitledMacIsNeverBlockedWhateverTheRelayRequires() async throws {
        let relay = Relay()
        relay.answer("refresh", reply("subscribed", token: try token(through: now.addingTimeInterval(day)), required: true))
        let m = model(relay)
        await m.refresh()
        XCTAssertTrue(m.requiresEntitlement)
        XCTAssertFalse(m.blocksClosedNotifications)
    }

    func testALateAnswerCannotUndoWhatANewerOneSaidAboutRequiring() async throws {
        let relay = Relay()
        relay.answer("refresh", reply("none", required: false))
        relay.answer("trial", reply("none", trialUsed: true, required: true))
        relay.hold("refresh")
        let m = model(relay)
        let refreshing = Task { await m.refresh() }
        try await until { relay.paths.contains("refresh") }
        await m.startTrial()
        relay.release("refresh")
        await refreshing.value
        XCTAssertTrue(m.requiresEntitlement)
    }

    // MARK: Whether the relay offers the subscription

    func testNothingIsOfferedUntilTheRelayAnswers() {
        XCTAssertFalse(model(Relay()).offered)
    }

    func testARefreshStoresWhatTheRelayOffersAndItSurvivesALaunch() async throws {
        let relay = Relay()
        relay.answer("refresh", reply("none", offer: true))
        let m = model(relay)
        await m.refresh()
        XCTAssertTrue(m.offered)
        XCTAssertTrue(model(Relay()).offered, "read back from defaults before any network answer")
        relay.answer("refresh", reply("none", offer: false))
        await m.refresh()
        XCTAssertFalse(m.offered)
        XCTAssertFalse(model(Relay()).offered)
        relay.answer("refresh", reply("none"))
        await m.refresh()
        XCTAssertFalse(m.offered, "a reply without the field is not an offer")
    }

    // MARK: Before the relay first answers (founder, 2026-12-12: say only what is true either way, and keep asking)

    func testTheOfferIsUnknownUntilTheRelayFirstAnswers() async {
        let relay = Relay()
        let m = model(relay)
        XCTAssertEqual(m.offer, .unknown)
        relay.fail("refresh")
        await m.refresh()
        XCTAssertEqual(m.offer, .unknown, "an unreachable relay answered nothing")
        relay.answer("refresh", reply("none", offer: false))
        await m.refresh()
        XCTAssertEqual(m.offer, .closedBeta)
        XCTAssertEqual(model(Relay()).offer, .closedBeta, "read back from defaults before any network answer")
        relay.answer("refresh", reply("none", offer: true))
        await m.refresh()
        XCTAssertEqual(m.offer, .onSale)
    }

    private func eventually(_ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    /// A first launch offline: the screens that show the offer ask again every 30 seconds until the relay answers.
    func testKeepAskingRetriesEveryThirtySecondsUntilTheRelayAnswers() async {
        let relay = Relay()
        relay.fail("refresh")
        relay.fail("refresh")
        relay.answer("refresh", reply("none", offer: true))
        let sleeper = Sleeper()
        let m = model(relay, sleeper: sleeper)
        let asking = Task { await m.refreshUntilAnswered() }
        let first = await eventually { sleeper.requests.count == 1 }
        XCTAssertTrue(first, "no wait after the first failed ask")
        XCTAssertEqual(sleeper.requests, [30])
        sleeper.wake()
        _ = await eventually { sleeper.requests.count == 2 }
        sleeper.wake()
        await asking.value
        XCTAssertEqual(relay.paths, ["refresh", "refresh", "refresh"])
        XCTAssertEqual(m.offer, .onSale)
    }

    /// Once the relay has answered (on this launch or an earlier one), keeping asking costs nothing.
    func testKeepAskingAsksNothingOnceTheRelayHasAnswered() async {
        let relay = Relay()
        relay.answer("refresh", reply("none", offer: false))
        let m = model(relay)
        await m.refresh()
        await m.refreshUntilAnswered()
        XCTAssertEqual(relay.paths, ["refresh"])
        await model(relay).refreshUntilAnswered()
        XCTAssertEqual(relay.paths, ["refresh"], "an answer from an earlier launch counts")
    }

    /// The screen closing ends the asking.
    func testKeepAskingStopsWhenItsScreenCloses() async {
        let relay = Relay()
        relay.fail("refresh")
        let sleeper = Sleeper()
        let m = model(relay, sleeper: sleeper)
        let asking = Task { await m.refreshUntilAnswered() }
        _ = await eventually { sleeper.requests.count == 1 }
        asking.cancel()
        sleeper.wake()
        await asking.value
        XCTAssertEqual(relay.paths, ["refresh"])
    }

    // MARK: The paid-through date

    func testARefreshKeepsThePaidThroughDateAndItSurvivesALaunch() async throws {
        let relay = Relay()
        let paid = now.addingTimeInterval(30 * day)
        relay.answer("refresh", reply("subscribed", token: try token(through: paid.addingTimeInterval(3 * day)),
                                      trialUsed: true, paidThrough: paid))
        let m = model(relay)
        XCTAssertNil(m.paidThrough)
        await m.refresh()
        XCTAssertEqual(m.paidThrough, paid)
        XCTAssertEqual(model(Relay()).paidThrough, paid, "read back from defaults before any network answer")
    }

    func testAReplyWithoutPaidThroughClearsIt() async throws {
        let relay = Relay()
        let paid = now.addingTimeInterval(30 * day)
        let t = try token(through: paid.addingTimeInterval(3 * day))
        relay.answer("refresh", reply("subscribed", token: t, paidThrough: paid))
        relay.answer("refresh", reply("subscribed", token: t))
        let m = model(relay)
        await m.refresh()
        await m.refresh()
        XCTAssertNil(m.paidThrough, "an older relay sends none: the pane falls back to the token's through")
        XCTAssertNil(model(Relay()).paidThrough)
    }

    func testOnlyAPaidSubscriptionKeepsAPaidThroughDate() async throws {
        let relay = Relay()
        let through = now.addingTimeInterval(10 * day)
        relay.answer("refresh", reply("trial", token: try token("trial", through: through), paidThrough: through))
        relay.answer("refresh", reply("none", paidThrough: through))
        let m = model(relay)
        await m.refresh()
        XCTAssertNil(m.paidThrough, "a trial has nothing paid")
        await m.refresh()
        XCTAssertNil(m.paidThrough)
    }

    func testAFailedRefreshKeepsThePaidThroughDate() async throws {
        let relay = Relay()
        let paid = now.addingTimeInterval(30 * day)
        relay.answer("refresh", reply("subscribed", token: try token(through: paid.addingTimeInterval(3 * day)),
                                      paidThrough: paid))
        relay.fail("refresh")
        let m = model(relay)
        await m.refresh()
        await m.refresh()
        XCTAssertEqual(m.paidThrough, paid)
    }

    func testRefreshKeepsTheMacsList() async throws {
        let relay = Relay()
        relay.answer("refresh", reply("subscribed", token: try token(through: now.addingTimeInterval(day)), macs: macsJSON))
        let m = model(relay)
        await m.refresh()
        XCTAssertEqual(m.macs.map(\.id), ["h1", "h2"])
    }

    func testAFailedRefreshKeepsTheTokenAndGivesTheSevenDayGrace() async throws {
        let relay = Relay()
        let through = now.addingTimeInterval(-2 * day)
        let t = try token(through: through)
        let store = FakeStore(t)
        relay.fail("refresh")
        let m = model(relay, store: store)
        XCTAssertEqual(m.state, .none(trialUsed: false), "ended, and no refresh has failed yet")
        await m.refresh()
        XCTAssertEqual(store.token, t)
        XCTAssertEqual(m.state, .subscribed(through: through))
    }

    func testARefusedRefreshIsNotOfflineAndGivesNoGrace() async throws {
        let relay = Relay()
        let t = try token(through: now.addingTimeInterval(-2 * day))
        let store = FakeStore(t)
        relay.answer("refresh", 400, #"{"error":"bad_request"}"#)
        let m = model(relay, store: store)
        await m.refresh()
        XCTAssertEqual(m.state, .none(trialUsed: false))
        XCTAssertEqual(store.token, t, "a refusal is not an answer about the entitlement: the token stays")
    }

    func testAServerErrorCountsAsUnreachable() async throws {
        let relay = Relay()
        let through = now.addingTimeInterval(-2 * day)
        relay.answer("refresh", 503, "")
        let m = model(relay, store: FakeStore(try token(through: through)))
        await m.refresh()
        XCTAssertEqual(m.state, .subscribed(through: through))
    }

    func testTheGraceEndsSevenDaysAfterThrough() async throws {
        let relay = Relay()
        relay.fail("refresh")
        let m = model(relay, store: FakeStore(try token(through: now.addingTimeInterval(-8 * day))))
        await m.refresh()
        XCTAssertEqual(m.state, .none(trialUsed: false))
    }

    func testASuccessfulRefreshEndsTheGrace() async throws {
        let relay = Relay()
        let through = now.addingTimeInterval(-2 * day)
        relay.fail("refresh")
        relay.answer("refresh", reply("subscribed", token: try token(through: through)))
        let m = model(relay, store: FakeStore(try token(through: through)))
        await m.refresh()
        XCTAssertTrue(m.isEntitled)
        await m.refresh()
        XCTAssertFalse(m.isEntitled)
    }

    /// Review Focus 3, from the relay's side: a token for another device id is discarded, never stored.
    func testAReplyTokenForAnotherMacIsDiscarded() async throws {
        let relay = Relay()
        let store = FakeStore()
        relay.answer("refresh", reply("subscribed", token: try token(deviceId: "dev-2", through: now.addingTimeInterval(day))))
        let m = model(relay, store: store)
        await m.refresh()
        XCTAssertNil(store.token)
        XCTAssertEqual(m.state, .none(trialUsed: false))
    }

    func testWithoutADeviceIdNothingReachesTheRelay() async {
        let relay = Relay()
        let m = model(relay, deviceId: nil)
        await m.refresh()
        await m.startTrial()
        XCTAssertEqual(relay.paths, [])
    }

    // MARK: Trial

    func testStartTrialMovesToFourteenDays() async throws {
        let relay = Relay()
        let through = now.addingTimeInterval(14 * day)
        relay.answer("trial", reply("trial", token: try token("trial", through: through), trialUsed: true))
        let m = model(relay)
        await m.startTrial()
        XCTAssertEqual(relay.paths, ["trial"])
        XCTAssertEqual(m.state, .trial(daysLeft: 14, through: through))
        XCTAssertTrue(m.isEntitled)
    }

    // MARK: Sign-in

    func testRequestSignInSaysEmailSentWhateverTheRelaySays() async {
        let relay = Relay()
        relay.answer("link", 400, #"{"error":"bad_request"}"#)
        relay.answer("link", #"{"ok":true}"#)
        let m = model(relay)
        await m.requestSignIn(email: "someone@example.example")
        XCTAssertEqual(m.signInStep, .emailSent)
        m.signInStep = .idle
        await m.requestSignIn(email: "someone@example.example")
        XCTAssertEqual(m.signInStep, .emailSent)
        XCTAssertEqual(relay.body(1), ["deviceId": "dev-1", "email": "someone@example.example"])
    }

    func testRequestSignInThatCannotReachTheRelayFails() async {
        let relay = Relay()
        relay.fail("link")
        let m = model(relay)
        await m.requestSignIn(email: "someone@example.example")
        guard case .failed = m.signInStep else { return XCTFail("\(m.signInStep)") }
    }

    func testEnterCodeClaimsWithTheCode() async throws {
        let relay = Relay()
        let through = now.addingTimeInterval(300 * day)
        relay.answer("claim", reply("subscribed", token: try token(through: through), macs: macsJSON))
        let m = model(relay)
        m.signInStep = .emailSent
        await m.enterCode(" 12345678 ")
        XCTAssertEqual(relay.body(0), ["deviceId": "dev-1", "model": "Mac16,12", "code": "12345678"])
        XCTAssertEqual(m.state, .subscribed(through: through))
        XCTAssertEqual(m.signInStep, .idle)
    }

    func testAMalformedCodeNeverReachesTheRelay() async {
        let relay = Relay()
        let m = model(relay)
        await m.enterCode("12345")
        await m.enterCode("123456")
        await m.enterCode("1234567")
        await m.enterCode("abcdefgh")
        XCTAssertEqual(relay.paths, [])
        XCTAssertEqual(m.signInStep, .failed("Enter the 8-digit code from the email."))
    }

    func testARefusedCodeFails() async {
        let relay = Relay()
        relay.answer("claim", 400, #"{"error":"invalid"}"#)
        let m = model(relay)
        await m.enterCode("12345678")
        guard case .failed = m.signInStep else { return XCTFail("\(m.signInStep)") }
        XCTAssertFalse(m.isEntitled)
    }

    /// Founder, 2026-12-09: a failed sign-in can be dismissed, back to where the pane started.
    func testCancelSignInAfterAFailureReturnsToIdle() async {
        let relay = Relay()
        relay.answer("claim", 400, #"{"error":"invalid"}"#)
        let m = model(relay)
        await m.enterCode("12345678")
        guard case .failed = m.signInStep else { return XCTFail("\(m.signInStep)") }
        m.cancelSignIn()
        XCTAssertEqual(m.signInStep, .idle)
    }

    /// A claim in flight when Cancel is pressed cannot bring a prompt back when its 409 lands.
    func testA409ArrivingAfterCancelIsIgnored() async throws {
        for body in [chooseJSON, #"{"error":"too_many_macs","macs":\#(macsJSON)}"#] {
            let relay = Relay()
            relay.answer("claim", 409, body)
            relay.hold("claim")
            let m = model(relay)
            m.signInStep = .emailSent
            let claiming = Task { await m.enterCode("12345678") }
            try await until { relay.paths.contains("claim") }
            m.cancelSignIn()
            relay.release("claim")
            await claiming.value
            XCTAssertEqual(m.signInStep, .idle, body)
            await m.chooseSubscription("s1")
            await m.removeMac("h1")
            XCTAssertFalse(relay.body(relay.paths.count - 1).keys.contains("code"), "nothing pending: \(body)")
        }
    }

    /// A success after Cancel leaves the pane idle; the relay did link the Mac, so a refresh shows what holds.
    func testASuccessArrivingAfterCancelLeavesThePaneIdleAndRefreshes() async throws {
        let relay = Relay()
        let t = try token(through: now.addingTimeInterval(day))
        relay.answer("claim", reply("subscribed", token: t))
        relay.answer("refresh", reply("subscribed", token: t))
        relay.hold("claim")
        let m = model(relay)
        m.signInStep = .emailSent
        let claiming = Task { await m.enterCode("12345678") }
        try await until { relay.paths.contains("claim") }
        m.cancelSignIn()
        relay.release("claim")
        await claiming.value
        XCTAssertEqual(m.signInStep, .idle)
        XCTAssertEqual(relay.paths, ["claim", "refresh"])
        XCTAssertTrue(m.isEntitled)
    }

    /// A refused claim after Cancel shows no failure.
    func testARefusalArrivingAfterCancelIsIgnored() async throws {
        let relay = Relay()
        relay.answer("claim", 400, #"{"error":"invalid"}"#)
        relay.hold("claim")
        let m = model(relay)
        m.signInStep = .emailSent
        let claiming = Task { await m.enterCode("12345678") }
        try await until { relay.paths.contains("claim") }
        m.cancelSignIn()
        relay.release("claim")
        await claiming.value
        XCTAssertEqual(m.signInStep, .idle)
    }

    /// Cancel on the too-many-Macs list drops the pending claim: a later Remove is a plain Mac removal, and a link
    /// arriving afterwards is claimed, not ignored.
    func testCancelSignInDropsThePendingClaim() async throws {
        let relay = Relay()
        relay.answer("claim", 409, #"{"error":"too_many_macs","macs":\#(macsJSON)}"#)
        relay.answer("macs/remove", reply("none"))
        relay.answer("claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        await m.enterCode("12345678")
        guard case .tooManyMacs = m.signInStep else { return XCTFail("\(m.signInStep)") }
        m.cancelSignIn()
        XCTAssertEqual(m.signInStep, .idle)
        await m.removeMac("h1")
        XCTAssertEqual(relay.paths, ["claim", "macs/remove"])
        _ = await m.open(URL(string: "farnsworth://signin?t=\(validToken)")!)
        XCTAssertEqual(relay.paths, ["claim", "macs/remove", "claim"])
        XCTAssertEqual(relay.body(2), ["deviceId": "dev-1", "model": "Mac16,12", "token": validToken])
    }

    func testTooManyMacsShowsTheListAndRemoveMacReclaimsWithRemove() async throws {
        let relay = Relay()
        relay.answer("claim", 409, #"{"error":"too_many_macs","macs":\#(macsJSON)}"#)
        relay.answer("claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        await m.enterCode("12345678")
        guard case .tooManyMacs(let macs) = m.signInStep else { return XCTFail("\(m.signInStep)") }
        XCTAssertEqual(macs.map(\.id), ["h1", "h2"])
        await m.removeMac("h2")
        XCTAssertEqual(relay.paths, ["claim", "claim"])
        XCTAssertEqual(relay.body(1), ["deviceId": "dev-1", "model": "Mac16,12", "code": "12345678", "remove": "h2"])
        XCTAssertTrue(m.isEntitled)
        XCTAssertEqual(m.signInStep, .idle)
    }

    // MARK: Which subscription (item 13)

    private let chooseJSON = #"{"error":"choose_subscription","subscriptions":[{"id":"s1","through":1900000000000,"comp":false,"macs":["MacBook Air"],"current":true},{"id":"s2","through":1850000000000,"comp":false,"macs":[],"current":false}]}"#

    func testChooseSubscriptionShowsTheOptionsAndChoosingClaimsAgainWithChoose() async throws {
        let relay = Relay()
        relay.answer("claim", 409, chooseJSON)
        relay.answer("claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        await m.enterCode("12345678")
        guard case .chooseSubscription(let options) = m.signInStep else { return XCTFail("\(m.signInStep)") }
        XCTAssertEqual(options.map(\.id), ["s1", "s2"])
        XCTAssertFalse(m.isEntitled)
        await m.chooseSubscription("s2")
        XCTAssertEqual(relay.paths, ["claim", "claim"])
        XCTAssertEqual(relay.body(1), ["deviceId": "dev-1", "model": "Mac16,12", "code": "12345678", "choose": "s2"])
        XCTAssertTrue(m.isEntitled)
        XCTAssertEqual(m.signInStep, .idle)
    }

    func testChoosingFromALinkClaimsAgainWithTheSameToken() async throws {
        let relay = Relay()
        relay.answer("claim", 409, chooseJSON)
        relay.answer("claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        _ = await m.open(URL(string: "farnsworth://signin?t=\(validToken)")!)
        await m.chooseSubscription("s1")
        XCTAssertEqual(relay.body(1), ["deviceId": "dev-1", "model": "Mac16,12", "token": validToken, "choose": "s1"])
    }

    /// The chosen subscription has its Macs: the too-many-Macs prompt follows, and its Remove keeps the choice.
    func testTooManyMacsAfterAChoiceCarriesTheChoiceIntoTheRemove() async throws {
        let relay = Relay()
        relay.answer("claim", 409, chooseJSON)
        relay.answer("claim", 409, #"{"error":"too_many_macs","macs":\#(macsJSON)}"#)
        relay.answer("claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        await m.enterCode("12345678")
        await m.chooseSubscription("s2")
        guard case .tooManyMacs = m.signInStep else { return XCTFail("\(m.signInStep)") }
        await m.removeMac("h1")
        XCTAssertEqual(relay.paths, ["claim", "claim", "claim"])
        XCTAssertEqual(relay.body(2), ["deviceId": "dev-1", "model": "Mac16,12", "code": "12345678",
                                       "remove": "h1", "choose": "s2"])
        XCTAssertTrue(m.isEntitled)
    }

    /// A claim without a choice that hits too_many_macs does not send one on its Remove.
    func testTooManyMacsWithoutAChoiceSendsNoChoose() async throws {
        let relay = Relay()
        relay.answer("claim", 409, #"{"error":"too_many_macs","macs":\#(macsJSON)}"#)
        relay.answer("claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        await m.enterCode("12345678")
        await m.removeMac("h1")
        XCTAssertNil(relay.body(1)["choose"])
    }

    func testCancelOnTheChoiceDropsTheClaimAndALaterLinkIsClaimed() async throws {
        let relay = Relay()
        relay.answer("claim", 409, chooseJSON)
        relay.answer("claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        await m.enterCode("12345678")
        m.cancelSignIn()
        XCTAssertEqual(m.signInStep, .idle)
        await m.chooseSubscription("s1")
        XCTAssertEqual(relay.paths, ["claim"], "nothing pending, so a stray choice sends nothing")
        _ = await m.open(URL(string: "farnsworth://signin?t=\(validToken)")!)
        XCTAssertEqual(relay.body(1), ["deviceId": "dev-1", "model": "Mac16,12", "token": validToken])
    }

    /// As with the too-many-Macs list, a link arriving while the person picks a subscription is ignored.
    func testALinkDuringTheChoiceIsIgnored() async throws {
        let relay = Relay()
        relay.answer("claim", 409, chooseJSON)
        let m = model(relay)
        await m.enterCode("12345678")
        let handled = await m.open(URL(string: "farnsworth://signin?t=\(String(repeating: "B", count: 43))")!)
        XCTAssertTrue(handled)
        XCTAssertEqual(relay.paths, ["claim"])
        guard case .chooseSubscription = m.signInStep else { return XCTFail("\(m.signInStep)") }
    }

    /// A choice with no options cannot be answered: it reads as a failed sign-in.
    func testAnEmptyChoiceFails() async {
        let relay = Relay()
        relay.answer("claim", 409, #"{"error":"choose_subscription","subscriptions":[]}"#)
        let m = model(relay)
        await m.enterCode("12345678")
        XCTAssertEqual(m.signInStep, .failed("Could not sign in. Try again."))
    }

    func testRemoveMacWhileSubscribedUsesMacsRemove() async throws {
        let relay = Relay()
        relay.answer("macs/remove", reply("subscribed", token: try token(through: now.addingTimeInterval(day)),
                                          macs: #"[{"id":"h1","model":"MacBook Air","lastSeen":1}]"#))
        let m = model(relay)
        await m.removeMac("h2")
        XCTAssertEqual(relay.paths, ["macs/remove"])
        XCTAssertEqual(relay.body(0), ["deviceId": "dev-1", "remove": "h2"])
        XCTAssertEqual(m.macs.map(\.id), ["h1"])
    }

    func testAFailedTrialOrRemoveSetsLastActionFailedAndTheNextSuccessClearsIt() async throws {
        let relay = Relay()
        relay.fail("trial")
        relay.answer("trial", reply("trial", token: try token("trial", through: now.addingTimeInterval(14 * day)),
                                    trialUsed: true))
        relay.fail("macs/remove")
        relay.answer("macs/remove", reply("none"))
        let m = model(relay)
        XCTAssertFalse(m.lastActionFailed)
        await m.startTrial()
        XCTAssertTrue(m.lastActionFailed)
        await m.startTrial()
        XCTAssertFalse(m.lastActionFailed)
        await m.removeMac("h2")
        XCTAssertTrue(m.lastActionFailed)
        await m.removeMac("h2")
        XCTAssertFalse(m.lastActionFailed)
    }

    func testARefusalIsNotAFailureToReachAndRefreshesTheState() async throws {
        let relay = Relay()
        relay.answer("trial", 403, #"{"error":"trial_used"}"#)
        relay.answer("refresh", reply("none", trialUsed: true))
        relay.answer("macs/remove", 400, #"{"error":"bad_request"}"#)
        relay.answer("refresh", reply("none", trialUsed: true))
        let m = model(relay)
        await m.startTrial()
        XCTAssertFalse(m.lastActionFailed, "a refusal is an answer: retrying cannot help")
        XCTAssertEqual(relay.paths, ["trial", "refresh"])
        await m.removeMac("h2")
        XCTAssertFalse(m.lastActionFailed)
        XCTAssertEqual(relay.paths, ["trial", "refresh", "macs/remove", "refresh"])
    }

    func testA503IsAFailureToReach() async {
        let relay = Relay()
        relay.answer("trial", 503, "{}")
        relay.answer("macs/remove", 503, "{}")
        let m = model(relay)
        await m.startTrial()
        XCTAssertTrue(m.lastActionFailed)
        await m.removeMac("h2")
        XCTAssertTrue(m.lastActionFailed)
    }

    func testAnUnreadableDeviceIdIsAFailureForTrialAndRemove() async {
        let m = model(Relay(), deviceId: nil)
        await m.startTrial()
        XCTAssertTrue(m.lastActionFailed)
        let n = model(Relay(), deviceId: nil)
        await n.removeMac("h2")
        XCTAssertTrue(n.lastActionFailed)
    }

    // MARK: Links back into the app

    func testOpenASignInLinkClaimsWithItsToken() async throws {
        let relay = Relay()
        relay.answer("claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        let handled = await m.open(URL(string: "farnsworth://signin?t=\(validToken)")!)
        XCTAssertTrue(handled)
        XCTAssertEqual(relay.body(0), ["deviceId": "dev-1", "model": "Mac16,12", "token": validToken])
        XCTAssertTrue(m.isEntitled)
    }

    func testTooManyMacsFromALinkReclaimsWithTheSameToken() async throws {
        let relay = Relay()
        relay.answer("claim", 409, #"{"error":"too_many_macs","macs":\#(macsJSON)}"#)
        relay.answer("claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        _ = await m.open(URL(string: "farnsworth://signin?t=\(validToken)")!)
        await m.removeMac("h1")
        XCTAssertEqual(relay.body(1), ["deviceId": "dev-1", "model": "Mac16,12", "token": validToken, "remove": "h1"])
    }

    func testOpenACheckoutLinkClaimsTheSession() async throws {
        let relay = Relay()
        relay.answer("checkout/claim", reply("subscribed", token: try token(through: now.addingTimeInterval(365 * day))))
        let m = model(relay)
        let handled = await m.open(URL(string: "farnsworth://checkout?session=cs_test_a1B2")!)
        XCTAssertTrue(handled)
        XCTAssertEqual(relay.body(0), ["deviceId": "dev-1", "model": "Mac16,12", "session": "cs_test_a1B2"])
        XCTAssertTrue(m.isEntitled)
    }

    func testTooManyMacsFromCheckoutReclaimsTheSessionWithRemove() async throws {
        let relay = Relay()
        relay.answer("checkout/claim", 409, #"{"error":"too_many_macs","macs":\#(macsJSON)}"#)
        relay.answer("checkout/claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        _ = await m.open(URL(string: "farnsworth://checkout?session=cs_test_1")!)
        await m.removeMac("h1")
        XCTAssertEqual(relay.paths, ["checkout/claim", "checkout/claim"])
        XCTAssertEqual(relay.body(1), ["deviceId": "dev-1", "model": "Mac16,12", "session": "cs_test_1", "remove": "h1"])
    }

    /// Any web page can open a well-formed link: one arriving while the too-many-Macs list is up is ignored.
    func testALinkDuringTheTooManyMacsPromptIsIgnored() async throws {
        let relay = Relay()
        relay.answer("claim", 409, #"{"error":"too_many_macs","macs":\#(macsJSON)}"#)
        relay.answer("claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        await m.enterCode("12345678")
        let other = String(repeating: "B", count: 43)
        let handled = await m.open(URL(string: "farnsworth://signin?t=\(other)")!)
        let checkout = await m.open(URL(string: "farnsworth://checkout?session=cs_other")!)
        XCTAssertTrue(handled)
        XCTAssertTrue(checkout)
        XCTAssertEqual(relay.paths, ["claim"])
        guard case .tooManyMacs = m.signInStep else { return XCTFail("\(m.signInStep)") }
        await m.removeMac("h1")
        XCTAssertEqual(relay.body(1), ["deviceId": "dev-1", "model": "Mac16,12", "code": "12345678", "remove": "h1"])
    }

    /// Final review: a link handled while Settings is closed (or on another tab) must still show what happened (a
    /// fourth Mac, an expired or used link), so handling one asks for the Subscription tab and opens Settings.
    func testHandlingALinkOpensSettingsOnSubscription() async throws {
        let relay = Relay()
        relay.answer("claim", 400, #"{"error":"used"}"#)
        relay.answer("checkout/claim", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let navigation = SettingsNavigation()
        navigation.requested = .general
        var opened = 0
        navigation.openSettings = { opened += 1 }
        let m = model(relay, navigation: navigation)
        _ = await m.open(URL(string: "mailto:someone@example.example")!)
        _ = await m.open(URL(string: "farnsworth://signin?t=abc")!)
        XCTAssertEqual(navigation.requested, .general, "a link that is not ours asks for nothing")
        XCTAssertEqual(opened, 0)
        _ = await m.open(URL(string: "farnsworth://signin?t=\(validToken)")!)
        XCTAssertEqual(navigation.requested, .subscription)
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(m.signInStep, .failed("That link or code is no longer valid. Ask for a new email."))
        navigation.requested = .general
        _ = await m.open(URL(string: "farnsworth://checkout?session=cs_test_1")!)
        XCTAssertEqual(navigation.requested, .subscription)
        XCTAssertEqual(opened, 2)
    }

    /// Final review: Subscribe on a Mac the relay already counts as subscribed (409 already_subscribed) says so and
    /// refreshes, rather than the could-not-reach line.
    func testSubscribeOnASubscribedMacSaysSoAndRefreshes() async throws {
        let relay = Relay()
        relay.answer("checkout", 409, #"{"error":"already_subscribed"}"#)
        relay.answer("refresh", reply("subscribed", token: try token(through: now.addingTimeInterval(day))))
        let m = model(relay)
        let url = await m.subscribeURL()
        XCTAssertNil(url)
        XCTAssertEqual(m.subscribeNotice, "This Mac already has a subscription.")
        XCTAssertEqual(relay.paths, ["checkout", "refresh"])
        XCTAssertTrue(m.isEntitled)

        relay.answer("checkout", 502, #"{"error":"stripe_unavailable"}"#)
        _ = await m.subscribeURL()
        XCTAssertNil(m.subscribeNotice, "any other failure is not this notice")
        XCTAssertEqual(relay.paths, ["checkout", "refresh", "checkout"])
    }

    /// The relay stopped offering the subscription after this screen was drawn (final review, 2026-12-11): a
    /// refused Subscribe refreshes, which brings `offered` back false, and says nothing is wrong.
    func testSubscribeRefusedAsNotOfferedRefreshesInsteadOfFailing() async throws {
        let relay = Relay()
        relay.answer("checkout", 403, #"{"error":"not_offered"}"#)
        relay.answer("refresh", reply("none", offer: false))
        let m = model(relay)
        let url = await m.subscribeURL()
        XCTAssertNil(url)
        XCTAssertNil(m.subscribeNotice)
        XCTAssertEqual(relay.paths, ["checkout", "refresh"])
        XCTAssertFalse(m.offered)
    }

    func testOpenRefusesEverythingElse() async {
        let relay = Relay()
        let m = model(relay)
        let urls = [
            "mailto:someone@example.example",
            "farnsworth://signin?t=abc",
            "farnsworth://signin?t=\(validToken)A",
            "farnsworth://signin?t=\(String(repeating: "A", count: 42))%2B",
            "farnsworth://signin",
            "farnsworth://checkout?session=pi_123",
            "farnsworth://checkout?session=cs_",
            "farnsworth://checkout?session=cs_a-b",
            "farnsworth://other?t=\(validToken)",
            "https://push.farnsworthsteps.com/signin?t=\(validToken)",
        ]
        for string in urls {
            let handled = await m.open(URL(string: string)!)
            XCTAssertFalse(handled, string)
        }
        XCTAssertEqual(relay.paths, [])
    }

    // MARK: Stripe pages

    func testSubscribeAndManageURLsMustBeHTTPS() async {
        let relay = Relay()
        relay.answer("checkout", #"{"url":"https://checkout.stripe.com/c/pay/x"}"#)
        relay.answer("checkout", #"{"url":"http://checkout.stripe.com/c/pay/x"}"#)
        relay.answer("portal", #"{"url":"https://billing.stripe.com/p/session/x"}"#)
        relay.answer("portal", #"{"url":"javascript:alert(1)"}"#)
        let m = model(relay)
        let subscribe = await m.subscribeURL()
        XCTAssertEqual(subscribe?.absoluteString, "https://checkout.stripe.com/c/pay/x")
        let insecure = await m.subscribeURL()
        XCTAssertNil(insecure)
        let manage = await m.manageURL()
        XCTAssertEqual(manage?.absoluteString, "https://billing.stripe.com/p/session/x")
        let script = await m.manageURL()
        XCTAssertNil(script)
        relay.fail("portal")
        let unreachable = await m.manageURL()
        XCTAssertNil(unreachable)
    }
}

final class MacModelNameTests: XCTestCase {
    func testCurrentIsNonEmptyAndAtMost64() {
        let name = MacModelName.current()
        XCTAssertFalse(name.isEmpty)
        XCTAssertLessThanOrEqual(name.count, 64)
    }

    func testCutCountsCharacters() {
        XCTAssertEqual(MacModelName.cut(String(repeating: "é", count: 70)).count, 64)
        XCTAssertEqual(MacModelName.cut("  Mac16,12\n"), "Mac16,12")
    }

    func testProductNameReadsUpToTheNul() {
        XCTAssertEqual(MacModelName.string(fromNulTerminated: Data("MacBook Air (13-inch, M4, 2025)\0\0".utf8)),
                       "MacBook Air (13-inch, M4, 2025)")
        XCTAssertNil(MacModelName.string(fromNulTerminated: Data([0])))
    }
}

import XCTest
@testable import FarnsworthUI

/// GRE-284 Task 11: when the app asks the registrar to refresh. At start, on a change to an
/// account's push switch or `NotificationSetting`, and on a timer; never for an unrelated default.
@MainActor
final class PushRefreshScheduleTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }

    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "PushRefreshScheduleTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func settle(_ counter: Counter, to expected: Int, within: Duration = .seconds(2)) async throws {
        let end = ContinuousClock.now + within
        while counter.value < expected, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
    }

    private func schedule(_ counter: Counter, period: Duration = .seconds(3600)) -> PushRefreshSchedule {
        PushRefreshSchedule(defaults: defaults, settle: .milliseconds(30), period: period) { counter.bump() }
    }

    func testStartRefreshesOnce() async throws {
        let counter = Counter()
        let s = schedule(counter)
        s.start()
        try await settle(counter, to: 1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(counter.value, 1)
        s.stop()
    }

    func testASwitchOrNotificationSettingChangeRefreshesOnce() async throws {
        let counter = Counter()
        let s = schedule(counter)
        s.start()
        try await settle(counter, to: 1)

        defaults.set(true, forKey: "push.enabled.a")
        try await settle(counter, to: 2)
        XCTAssertEqual(counter.value, 2)

        defaults.set("none", forKey: "notifications.a")
        try await settle(counter, to: 3)
        XCTAssertEqual(counter.value, 3)
        s.stop()
    }

    func testABurstOfChangesRefreshesOnce() async throws {
        let counter = Counter()
        let s = schedule(counter)
        s.start()
        try await settle(counter, to: 1)
        defaults.set(true, forKey: "push.enabled.a")
        defaults.set(true, forKey: "push.enabled.b")
        defaults.set("allMail", forKey: "notifications.a")
        try await settle(counter, to: 2)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(counter.value, 2)
        s.stop()
    }

    func testAnUnrelatedDefaultOrTheRegistrarsOwnKeysDoNotRefresh() async throws {
        let counter = Counter()
        let s = schedule(counter)
        s.start()
        try await settle(counter, to: 1)
        defaults.set("x", forKey: "sidebarFoldedLabels")
        // The registrar writes these itself; reacting to them would loop.
        defaults.set("KEY", forKey: "push.key.a")
        defaults.set("dev", forKey: "push.deviceId")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(counter.value, 1)
        s.stop()
    }

    /// Subscription plan, Task 10: the entitlement refresh rides the daily tick, not a second timer, and not
    /// `start()` or a switch change (the app refreshes the entitlement itself at launch).
    func testOnPeriodFiresOnTheTimerOnly() async throws {
        let counter = Counter()
        let ticks = Counter()
        let s = schedule(counter, period: .milliseconds(60))
        s.onPeriod = { ticks.bump() }
        s.start()
        XCTAssertEqual(ticks.value, 0)
        try await settle(ticks, to: 2)
        XCTAssertGreaterThanOrEqual(ticks.value, 2)
        s.stop()
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ e: String) { lock.withLock { list.append(e) } }
        var value: [String] { lock.withLock { list } }
    }

    /// Final review, renewal gap: on the daily tick the subscription refresh finishes BEFORE the push refresh
    /// starts, so registration reads the renewed entitlement, not yesterday's one that just ran out.
    func testTheDailyTickAwaitsTheSubscriptionRefreshBeforeThePushRefresh() async throws {
        let events = Events()
        // The first push (a detached task at start) must land before the first period: 1 s leaves a slow
        // runner room, where 80 ms did not.
        let s = PushRefreshSchedule(defaults: defaults, settle: .milliseconds(30), period: .seconds(1)) {
            events.add("push")
        }
        s.onPeriod = {
            events.add("sub-start")
            try? await Task.sleep(for: .milliseconds(150))
            events.add("sub-end")
        }
        s.start()
        let end = ContinuousClock.now + .seconds(10)
        while events.value.filter({ $0 == "push" }).count < 2, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        s.stop()
        XCTAssertEqual(Array(events.value.prefix(4)), ["push", "sub-start", "sub-end", "push"])
    }

    func testTheTimerRefreshesAgain() async throws {
        let counter = Counter()
        let s = schedule(counter, period: .milliseconds(60))
        s.start()
        try await settle(counter, to: 3)
        XCTAssertGreaterThanOrEqual(counter.value, 3)
        s.stop()
    }
}

import XCTest
@testable import FarnsworthUI

@MainActor
final class SyncSchedulerTests: XCTestCase {
    @MainActor final class FakeSource: AppActivitySource {
        var activity: AppActivity
        private var handler: (@MainActor () -> Void)?
        init(_ a: AppActivity) { activity = a }
        func current() -> AppActivity { activity }
        func onChange(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
        /// Test helper: transition and notify (like NSApplication/NSWorkspace would).
        func transition(to a: AppActivity) { activity = a; handler?() }
    }

    /// A sleep hook that never completes, so the interval LOOP never ticks during a test —
    /// isolating the immediate-on-active / paused behavior from wall-clock ticks.
    private let neverSleep: @Sendable (Duration) async -> Void = { _ in
        // A long CANCELLABLE sleep: the loop Task is cancelled by stop()/restart(), which throws
        // here (swallowed by try?) — no leaked continuation. Still never completes within a test.
        try? await Task.sleep(for: .seconds(3600))
    }

    func testBecomingActiveFiresImmediately() async {
        let src = FakeSource(.inactive)
        var count = 0
        let sched = SyncScheduler(source: src, sync: { _ in count += 1 }, sleep: neverSleep)
        sched.start()
        src.transition(to: .active)
        await Task.yield()                      // let the fired sync Task run
        XCTAssertGreaterThanOrEqual(count, 1)   // immediate sync on becoming active
        sched.stop()
    }

    func testAsleepDoesNotFire() async {
        let src = FakeSource(.asleep)
        var count = 0
        let sched = SyncScheduler(source: src, sync: { _ in count += 1 }, sleep: { _ in })  // instant sleep
        sched.start()
        await Task.yield(); await Task.yield()
        XCTAssertEqual(count, 0)                 // paused: no polling while asleep
        sched.stop()
    }

    /// GRE-485. The scheduler drives BOTH the cadence tick and the immediate sync on becoming active,
    /// and one closure served both, so becoming active inherited the tick's answer and did not list
    /// labels. That is the commonest version of the bug the issue is about: make a label in Gmail web,
    /// ⌘-Tab back to a running Farnsworth, and it is still not there.
    func testBecomingActiveIsACatchUpAndListsLabels() async {
        let src = FakeSource(.inactive)
        var catchUps: [Bool] = []
        let sched = SyncScheduler(source: src, sync: { catchUps.append($0) }, sleep: neverSleep)
        sched.start()

        src.transition(to: .active)
        await Task.yield()

        XCTAssertEqual(catchUps, [true], "coming back to the app did not list labels")
        sched.stop()
    }

    /// And the poll is still a poll: one `labels.list` every 15s would buy nothing, because labels
    /// change maybe weekly.
    ///
    /// The sleep hook lets exactly ONE tick through and then parks. A plain instant sleep spins the
    /// loop forever against an `.active` source, which is why the instant hook above is safe only
    /// for `.asleep`, where the loop returns before ever sleeping.
    func testTheCadenceTickIsNotACatchUp() async {
        actor Ticks { var n = 0; func bump() -> Int { n += 1; return n } }
        let ticks = Ticks()
        let sleepOnce: @Sendable (Duration) async -> Void = { _ in
            if await ticks.bump() > 1 { try? await Task.sleep(for: .seconds(3600)) }
        }
        let src = FakeSource(.active)
        var catchUps: [Bool] = []
        let sched = SyncScheduler(source: src, sync: { catchUps.append($0) }, sleep: sleepOnce)

        sched.start()
        for _ in 0..<50 where catchUps.isEmpty { await Task.yield() }
        sched.stop()

        XCTAssertFalse(catchUps.isEmpty, "the loop never ticked, so this proves nothing")
        XCTAssertFalse(catchUps.contains(true), "a 15s poll listed labels")
    }

    /// Live, 2026-10-16: an activity change restarts the loop by cancelling it, and the cancellation
    /// reached the sync the loop was running. A sync in flight must finish as an ordinary sync.
    func testAnActivityChangeDoesNotCancelTheSyncInFlight() async {
        actor Ticks { var n = 0; func bump() -> Int { n += 1; return n } }
        let ticks = Ticks()
        let sleepOnce: @Sendable (Duration) async -> Void = { _ in
            if await ticks.bump() > 1 { try? await Task.sleep(for: .seconds(3600)) }
        }
        let src = FakeSource(.active)
        var release: CheckedContinuation<Void, Never>?
        var sawCancelled: Bool?
        let sched = SyncScheduler(source: src, sync: { catchingUp in
            guard !catchingUp, sawCancelled == nil, release == nil else { return }
            await withCheckedContinuation { release = $0 }
            sawCancelled = Task.isCancelled
        }, sleep: sleepOnce)

        sched.start()
        for _ in 0..<50 where release == nil { await Task.yield() }
        XCTAssertNotNil(release, "the loop never ticked, so this proves nothing")
        src.transition(to: .inactive)   // restart(): the loop is cancelled while its sync is in flight
        release?.resume()
        for _ in 0..<50 where sawCancelled == nil { await Task.yield() }
        sched.stop()

        XCTAssertEqual(sawCancelled, false, "switching apps cancelled the sync in flight")
    }
    /// GRE-284 step 3, live 2026-11-30: waking with the app in the background waited a whole 60 s
    /// interval before syncing, while the extension deferred to it. Waking syncs at once.
    func testWakingSyncsImmediately() async {
        let src = FakeSource(.asleep)
        var count = 0
        let sched = SyncScheduler(source: src, sync: { _ in count += 1 }, sleep: neverSleep)
        sched.start()
        src.transition(to: .inactive)
        for _ in 0..<10 where count == 0 { await Task.yield() }
        XCTAssertEqual(count, 1, "waking in the background did not sync at once")
        sched.stop()
    }

    /// Polling stops while asleep, so the scheduler says so: the heartbeat must not claim a sync that
    /// is not running. Reported on the edges only, not on every activity change.
    func testSleepAndWakeAreReported() async {
        let src = FakeSource(.inactive)
        var reports: [Bool] = []
        let sched = SyncScheduler(source: src, sync: { _ in }, sleep: neverSleep,
                                  asleepChanged: { reports.append($0) })
        sched.start()
        src.transition(to: .active)
        XCTAssertEqual(reports, [])
        src.transition(to: .asleep)
        src.transition(to: .asleep)
        XCTAssertEqual(reports, [true])
        src.transition(to: .inactive)
        src.transition(to: .active)
        XCTAssertEqual(reports, [true, false])
        sched.stop()
    }

    /// Started while already asleep: reported at once.
    func testStartingAsleepIsReported() async {
        let src = FakeSource(.asleep)
        var reports: [Bool] = []
        let sched = SyncScheduler(source: src, sync: { _ in }, sleep: neverSleep,
                                  asleepChanged: { reports.append($0) })
        sched.start()
        XCTAssertEqual(reports, [true])
        sched.stop()
    }

    /// Review of f7fbb6e3: the wake sync can fail while Wi-Fi reconnects, and the next try was the full
    /// 60 s interval, with the extension deferring all the while. After a wake the first wait is short.
    func testAfterWakingTheFirstWaitIsShort() async {
        actor Waits { var all: [Duration] = []; func add(_ d: Duration) { all.append(d) } }
        let waits = Waits()
        let record: @Sendable (Duration) async -> Void = { d in
            await waits.add(d)
            try? await Task.sleep(for: .seconds(3600))
        }
        let src = FakeSource(.inactive)
        let sched = SyncScheduler(source: src, sync: { _ in }, sleep: record)
        sched.start()
        for _ in 0..<20 { await Task.yield() }
        src.transition(to: .asleep)
        src.transition(to: .inactive)
        for _ in 0..<20 { await Task.yield() }
        src.transition(to: .active)
        for _ in 0..<20 { await Task.yield() }
        sched.stop()
        let all = await waits.all
        XCTAssertEqual(all, [SyncSchedulePolicy.interval(for: .inactive)!, SyncScheduler.afterWake,
                             SyncSchedulePolicy.interval(for: .active)!],
                       "the wait after waking was not short, or a later change kept it short")
    }
}

import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-284 step 3: what the running app hands the notification extension. A heartbeat while a mailbox
/// session syncs,
/// each account's history cursor as it syncs past it, and, the other way, the message ids the extension
/// already bannered, which the app's own announcement skips.
///
/// Two accounts throughout (the second-account rule): a cursor or a bannered id applied to the wrong
/// account shows up as a wrong id in the hand-off, or as a banner missing or extra.
@MainActor
final class PushHandoffTests: XCTestCase {
    private typealias N = NewMailNotificationTests
    private let a = Account.migratedID
    private let b = "second"
    private let launch = Date(timeIntervalSince1970: 1_000)

    // MARK: heartbeat (ruling R3: "a mailbox session is syncing and will banner")

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _now = Date(timeIntervalSince1970: 1_000)
        var now: Date {
            get { lock.withLock { _now } }
            set { lock.withLock { _now = newValue } }
        }
    }

    private func beating(_ clock: Clock) async throws -> (MailboxCoordinator, PushState, InMemoryPushStore) {
        let pushStore = InMemoryPushStore()
        let state = PushState(store: pushStore)
        let c = MailboxCoordinator(store: try await store(), flush: N.FakeFlush(), sync: N.TestSync(),
                                   notifications: N.Spy(), scopeDefaults: .transient(),
                                   notificationDefaults: .transient(), focusPauseDefaults: .transient(),
                                   now: { clock.now }, pushHandoff: .live(state: state))
        await c.start()
        return (c, state, pushStore)
    }

    /// Every tick beats, the idle ones included (they read no store, but they do write the heartbeat).
    func testAnIdleTickWritesTheHeartbeat() async throws {
        let clock = Clock()
        let (c, state, _) = try await beating(clock)
        c.syncStarted()
        await c.syncNow(reconcilingLabels: false)
        await c.syncNow(reconcilingLabels: false)        // idle
        clock.now = Date(timeIntervalSince1970: 5_000)
        XCTAssertFalse(state.appRunning(now: clock.now, within: 1), "precondition: the old beat is stale")
        await c.syncNow(reconcilingLabels: false)        // idle again
        XCTAssertTrue(state.appRunning(now: clock.now, within: 1), "an idle tick did not beat")
    }

    /// Starting the session's sync beats at once, before its first tick.
    func testStartingTheSyncBeatsAtOnce() async throws {
        let clock = Clock()
        let (c, state, _) = try await beating(clock)
        XCTAssertFalse(state.appRunning(now: clock.now, within: 1))
        c.syncStarted()
        XCTAssertTrue(state.appRunning(now: clock.now, within: 1))
    }

    /// The window closed: the session's sync stopped, so the extension must banner from now on.
    func testStoppingTheSyncClearsTheHeartbeat() async throws {
        let clock = Clock()
        let (c, state, pushStore) = try await beating(clock)
        c.syncStarted()
        await c.syncNow(reconcilingLabels: false)
        c.syncStopped()
        XCTAssertFalse(state.appRunning(now: clock.now, within: PushState.appRunningWindow))
        XCTAssertFalse(pushStore.allNames.contains("push_app_heartbeat"))
    }

    /// A tick can land after the stop (the scheduler is stopped from an unstructured task, and a sync
    /// started just before keeps running): it must not bring the heartbeat back.
    func testALateTickAfterTheStopWritesNoHeartbeat() async throws {
        let clock = Clock()
        let (c, state, _) = try await beating(clock)
        c.syncStarted()
        c.syncStopped()
        await c.syncNow(reconcilingLabels: false)
        XCTAssertFalse(state.appRunning(now: clock.now, within: PushState.appRunningWindow))
    }

    /// Two windows drive the same session (review M1): closing one must not stop the heartbeat while
    /// the other still syncs and banners.
    func testTwoStartsThenOneStopKeepsBeating() async throws {
        let clock = Clock()
        let (c, state, _) = try await beating(clock)
        c.syncStarted()
        c.syncStarted()
        c.syncStopped()
        XCTAssertTrue(state.appRunning(now: clock.now, within: 1), "one window closing cleared the beat")
        clock.now = Date(timeIntervalSince1970: 5_000)
        await c.syncNow(reconcilingLabels: false)
        XCTAssertTrue(state.appRunning(now: clock.now, within: 1), "the open window's tick did not beat")
    }

    /// The last window closing clears it, and a tick after that writes nothing.
    func testTheLastStopClearsAndALateTickWritesNothing() async throws {
        let clock = Clock()
        let (c, state, pushStore) = try await beating(clock)
        c.syncStarted()
        c.syncStarted()
        c.syncStopped()
        c.syncStopped()
        XCTAssertFalse(pushStore.allNames.contains("push_app_heartbeat"))
        await c.syncNow(reconcilingLabels: false)
        XCTAssertFalse(state.appRunning(now: clock.now, within: PushState.appRunningWindow))
        XCTAssertFalse(pushStore.allNames.contains("push_app_heartbeat"))
    }

    /// An extra stop never drives the count below zero: one start after it beats again.
    func testAnExtraStopDoesNotGoBelowZero() async throws {
        let clock = Clock()
        let (c, state, _) = try await beating(clock)
        c.syncStopped()
        c.syncStarted()
        await c.syncNow(reconcilingLabels: false)
        XCTAssertTrue(state.appRunning(now: clock.now, within: 1))
    }

    /// A coordinator no scheduler drives (previews, the launch sync before the window's task) claims
    /// nothing.
    func testNoHeartbeatBeforeTheSyncStarts() async throws {
        let clock = Clock()
        let (c, state, _) = try await beating(clock)
        await c.syncNow(reconcilingLabels: false)
        XCTAssertFalse(state.appRunning(now: clock.now, within: PushState.appRunningWindow))
    }

    /// Live 2026-11-30 (L4): asleep, the scheduler stops polling, but the heartbeat stayed fresh, so a
    /// push in the first 180 s of sleep (or of the display being off) was left to an app that was not
    /// syncing, and the banner waited for the wake. Asleep clears it, so the extension banners.
    func testAsleepClearsTheHeartbeat() async throws {
        let clock = Clock()
        let (c, state, pushStore) = try await beating(clock)
        c.syncStarted()
        await c.syncNow(reconcilingLabels: false)
        c.syncAsleep(true)
        XCTAssertFalse(state.appRunning(now: clock.now, within: PushState.appRunningWindow))
        XCTAssertFalse(pushStore.allNames.contains("push_app_heartbeat"))
    }

    /// A tick already under way when the Mac sleeps must not bring the heartbeat back.
    func testATickWhileAsleepWritesNoHeartbeat() async throws {
        let clock = Clock()
        let (c, state, _) = try await beating(clock)
        c.syncStarted()
        c.syncAsleep(true)
        await c.syncNow(reconcilingLabels: false)
        XCTAssertFalse(state.appRunning(now: clock.now, within: PushState.appRunningWindow))
    }

    /// Waking beats at once, and ticks beat again.
    func testWakingBeatsAgain() async throws {
        let clock = Clock()
        let (c, state, _) = try await beating(clock)
        c.syncStarted()
        c.syncAsleep(true)
        clock.now = Date(timeIntervalSince1970: 5_000)
        c.syncAsleep(false)
        XCTAssertTrue(state.appRunning(now: clock.now, within: 1), "waking did not beat")
        clock.now = Date(timeIntervalSince1970: 9_000)
        await c.syncNow(reconcilingLabels: false)
        XCTAssertTrue(state.appRunning(now: clock.now, within: 1), "a tick after waking did not beat")
    }

    /// Waking with no window syncing (the last one closed while asleep) claims nothing.
    func testWakingWithNoSyncClaimsNothing() async throws {
        let clock = Clock()
        let (c, state, _) = try await beating(clock)
        c.syncStarted()
        c.syncAsleep(true)
        c.syncStopped()
        c.syncAsleep(false)
        XCTAssertFalse(state.appRunning(now: clock.now, within: PushState.appRunningWindow))
    }

    /// Review of f7fbb6e3: the last window closed while asleep, then a window opened awake. No scheduler
    /// was left to report the wake, so the asleep flag stuck and no tick beat again: after 180 s the
    /// extension and the app both bannered.
    func testAWindowOpenedAfterOneClosedAsleepBeats() async throws {
        let clock = Clock()
        let (c, state, _) = try await beating(clock)
        c.syncStarted()
        c.syncAsleep(true)
        c.syncStopped()
        c.syncStarted()
        clock.now = Date(timeIntervalSince1970: 5_000)
        await c.syncNow(reconcilingLabels: false)
        XCTAssertTrue(state.appRunning(now: clock.now, within: 1), "the asleep flag outlived its last window")
    }

    // MARK: cursors

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _synced: [[String: String]] = []
        var synced: [[String: String]] { lock.withLock { _synced } }
        func record(_ cursors: [String: String]) { lock.withLock { _synced.append(cursors) } }
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@x.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@x.com", sortIndex: 1))
        for account in [a, b] {
            try await s.upsertLabels(["INBOX", "UNREAD", "TRASH", "SPAM"].map {
                Label(id: $0, name: $0, type: "system", accountId: account)
            })
        }
        return s
    }

    private func arrive(_ s: MailStore, _ id: String, account: String, at seconds: TimeInterval = 2_000) async throws {
        try await s.upsertThreads([Thread(id: "t-\(id)", accountId: account)])
        try await s.upsertMessages([Message(id: id, threadId: "t-\(id)", sender: "Ada <ada@x.com>", subject: id,
                                            internalDate: Date(timeIntervalSince1970: seconds), accountId: account)])
        try await s.upsertMessageLabels(["INBOX", "UNREAD"].map {
            MessageLabel(messageId: id, labelId: $0, accountId: account)
        })
    }

    private func coordinator(_ s: MailStore, _ spy: N.Spy, handoff: PushHandoff) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, flush: N.FakeFlush(), sync: N.TestSync(), notifications: spy,
                                   scopeDefaults: .transient(), notificationDefaults: .transient(),
                                   focusPauseDefaults: .transient(),
                                   now: { [launch] in launch }, pushHandoff: handoff)
        await c.start()
        return c
    }

    private func waitFor(_ recorder: Recorder, count: Int) async -> [[String: String]] {
        for _ in 0..<2000 {
            if recorder.synced.count >= count { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? await Task.sleep(for: .milliseconds(30))
        return recorder.synced
    }

    func testSyncHandsOffEachAccountsHistoryId() async throws {
        let s = try await store()
        try await s.setHistoryId("100", accountId: a)
        try await s.setHistoryId("200", accountId: b)
        let recorder = Recorder()
        let handoff = PushHandoff(synced: { recorder.record($0) }, bannered: { _ in [] })
        let c = await coordinator(s, N.Spy(), handoff: handoff)

        await c.syncNow(reconcilingLabels: false)

        let got = await waitFor(recorder, count: 1)
        XCTAssertEqual(got.last, [a: "100", b: "200"])
    }

    /// An idle tick hands nothing off (and reads nothing: `SyncTickRefreshTests`); a tick that brought
    /// mail and moved a cursor hands the new one off.
    func testOnlyAMovedCursorIsHandedOffAgain() async throws {
        let s = try await store()
        try await s.setHistoryId("100", accountId: a)
        try await s.setHistoryId("200", accountId: b)
        let recorder = Recorder()
        let c = await coordinator(s, N.Spy(), handoff: PushHandoff(synced: { recorder.record($0) }, bannered: { _ in [] }))
        await c.syncNow(reconcilingLabels: false)
        _ = await waitFor(recorder, count: 1)
        await c.syncNow(reconcilingLabels: false)
        let afterSecond = await waitFor(recorder, count: 2)
        XCTAssertEqual(afterSecond.count, 1, "an unchanged cursor was handed off again")

        try await s.setHistoryId("250", accountId: b)
        try await arrive(s, "b-new", account: b)
        await c.syncNow(reconcilingLabels: false)
        let got = await waitFor(recorder, count: 2)
        XCTAssertEqual(got.count, 2)
        XCTAssertEqual(got.last, [a: "100", b: "250"])
    }

    /// The live hand-off writes a cursor only for an account the extension knows (it has a ref), and
    /// only forward.
    func testLiveHandoffWritesForwardForRegisteredAccountsOnly() {
        let store = InMemoryPushStore()
        let state = PushState(store: store)
        state.setRef(PushAccountRef(accountID: "a1", legacyAccountID: "a1", pushKey: "k1", inboxOnly: true))
        state.setCursor("500", accountID: "a1")
        let live = PushHandoff.live(state: state)

        live.synced(["a1": "400", "a2": "900"])
        XCTAssertEqual(state.cursor(accountID: "a1"), "500", "the cursor moved back")
        XCTAssertNil(state.cursor(accountID: "a2"), "a cursor written for an account with no ref")

        live.synced(["a1": "600"])
        XCTAssertEqual(state.cursor(accountID: "a1"), "600")

        let t = Date(timeIntervalSince1970: 7_000)
        live.alive(t)
        XCTAssertTrue(state.appRunning(now: t, within: 1))
        live.ended()
        XCTAssertFalse(state.appRunning(now: t, within: 1))

        state.addBannered(["m1"], accountID: "a1")
        XCTAssertEqual(live.bannered("a1"), ["m1"])
        XCTAssertEqual(live.bannered("a2"), [])
    }

    // MARK: bannered

    private func posted(_ spy: N.Spy, containing expected: String) async -> [String] {
        for _ in 0..<2000 {
            if await spy.posted().contains(where: { $0.messageID == expected }) { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? await Task.sleep(for: .milliseconds(50))
        return await spy.posted().map(\.messageID).sorted()
    }

    /// `b-new` is listed under the FIRST account's bannered ids: it must still post, because the
    /// extension bannered nothing for the second account.
    func testAnnounceSkipsIdsTheExtensionBannered() async throws {
        let s = try await store()
        let spy = N.Spy()
        let a = self.a
        let handoff = PushHandoff(synced: { _ in }, bannered: { $0 == a ? ["a-shown", "b-new"] : [] })
        let c = await coordinator(s, spy, handoff: handoff)
        try await arrive(s, "a-shown", account: a)
        try await arrive(s, "a-new", account: a)
        try await arrive(s, "b-new", account: b)

        await c.syncNow(reconcilingLabels: false)

        let got = await posted(spy, containing: "b-new")
        XCTAssertEqual(got, ["a-new", "b-new"])
    }

    /// A skipped id still moves the watermark: it is not announced on a later tick either.
    func testABanneredIdIsNotAnnouncedLater() async throws {
        final class Ids: @unchecked Sendable {
            private let lock = NSLock()
            private var _ids: Set<String> = ["a-shown"]
            var ids: Set<String> {
                get { lock.withLock { _ids } }
                set { lock.withLock { _ids = newValue } }
            }
        }
        let listed = Ids()
        let s = try await store()
        let spy = N.Spy()
        let c = await coordinator(s, spy, handoff: PushHandoff(synced: { _ in }, bannered: { _ in listed.ids }))
        try await arrive(s, "a-shown", account: a)
        await c.syncNow(reconcilingLabels: false)
        listed.ids = []                       // fell off the extension's list
        try await arrive(s, "b-new", account: b, at: 3_000)
        await c.syncNow(reconcilingLabels: false)

        let got = await posted(spy, containing: "b-new")
        XCTAssertEqual(got, ["b-new"])
    }

    func testHandoffNoneChangesNothing() async throws {
        let s = try await store()
        try await s.setHistoryId("100", accountId: a)
        let spy = N.Spy()
        let c = await coordinator(s, spy, handoff: .none)
        try await arrive(s, "a-new", account: a)
        try await arrive(s, "b-new", account: b)

        await c.syncNow(reconcilingLabels: false)

        let got = await posted(spy, containing: "b-new")
        XCTAssertEqual(got, ["a-new", "b-new"])
        XCTAssertEqual(PushHandoff.none.bannered(a), [])
    }
}

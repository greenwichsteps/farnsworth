import XCTest
import AppKit
import Contacts
import MailStore
@testable import FarnsworthUI

/// The refresh of Google contacts at launch and every six hours, per account (GRE-381). The clock and
/// the sleep are injected: a sleep records what it was asked for and then waits to be cancelled, so a
/// test sees exactly one cycle unless it lets the clock run on.
@MainActor
final class ContactsLoopTests: XCTestCase {
    actor Refresher: ContactsRefreshing {
        let store: MailStore
        let failing: Set<String>
        /// Stamps with the loop's clock, as a real refresh stamps with its `now`.
        let clock: Clock
        private(set) var calls: [String] = []
        init(store: MailStore, failing: Set<String> = [], clock: Clock = Clock(Date(timeIntervalSince1970: 1_000_000))) {
            self.store = store; self.failing = failing; self.clock = clock
        }
        func refresh(accountId: String) async throws {
            calls.append(accountId)
            if failing.contains(accountId) { throw Boom() }
            // What a real refresh does: write the account's contacts, stamped.
            try await store.applyContacts(accountId: accountId, source: "contacts", people: [
                ContactPerson(resourceName: "people/1", name: "Ann \(accountId)",
                              emails: ["ann-\(accountId)@x.com"], photoURL: nil, deleted: false)],
                full: true, syncToken: nil, at: clock.now)
        }
    }
    struct Boom: Error {}
    /// Holds every refresh until released, and records how many ran at once.
    actor GatedRefresher: ContactsRefreshing {
        private(set) var calls: [String] = []
        private(set) var maxConcurrent = 0
        private var running = 0
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var released = false
        func refresh(accountId: String) async throws {
            calls.append(accountId)
            running += 1; maxConcurrent = max(maxConcurrent, running)
            if !released { await withCheckedContinuation { waiting.append($0) } }
            running -= 1
        }
        func release() { released = true; waiting.forEach { $0.resume() }; waiting = [] }
    }
    private struct FakeFetcher: PhotoFetching {
        func data(for url: URL) async throws -> Data { Data() }
    }
    private struct NoMac: MacContactsReading { func all(withImages: Bool) async -> [MacContact] { [] } }

    actor Sleeps {
        private(set) var all: [TimeInterval] = []
        func add(_ d: TimeInterval) { all.append(d) }
    }
    final class Clock: @unchecked Sendable { var now: Date; init(_ d: Date) { now = d } }

    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private let hour: TimeInterval = 3600
    private let granted = AccountServices.scopes(for: .contacts).joined(separator: " ")

    /// `usable` accounts have Contacts on and granted; the rest name what they lack.
    private func store(usable: [String], off: [String] = [], ungranted: [String] = []) async throws -> MailStore {
        let s = try MailStore()
        for (i, id) in (usable + off + ungranted).enumerated() {
            let on = !off.contains(id)
            let scopes = ungranted.contains(id) ? "" : granted
            try await s.upsertAccount(Account(id: id, email: "\(id)@x.com", sortIndex: i,
                                              enabledServices: on ? "contacts" : "", grantedScopes: scopes))
        }
        return s
    }

    private func stamp(_ s: MailStore, _ id: String, at: Date) async throws {
        try await s.applyContacts(accountId: id, source: "contacts", people: [], full: true,
                                  syncToken: nil, at: at)
    }

    private func photos(_ s: MailStore) -> ContactPhotos {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cl-\(UUID())")
        return ContactPhotos(store: s, cache: ContactPhotoCache(directory: dir, fetcher: FakeFetcher()),
                             mac: NoMac(), macEnabled: { false })
    }

    private func loop(_ s: MailStore, _ r: Refresher, photos: ContactPhotos?, sleeps: Sleeps,
                      clock: Clock? = nil, expired: Set<String> = [], macOn: Bool = false,
                      center: NotificationCenter = NotificationCenter()) -> ContactsLoop {
        let clock = clock ?? Clock(t0)
        return ContactsLoop(store: s, refresher: r, photos: photos,
                            sleep: { d in
                                await sleeps.add(d)
                                try await Task.sleep(for: .seconds(3600))
                            },
                            now: { clock.now },
                            signInExpired: { expired.contains($0) },
                            macEnabled: { macOn }, center: center, holdsContactStore: false)
    }

    /// Runs the loop until `until` holds (10 s deadline), then cancels it and waits for it to end.
    private func run(_ loop: ContactsLoop, until: @escaping () async -> Bool) async {
        let task = Task { await loop.run() }
        let deadline = Date().addingTimeInterval(10)
        while await !until() && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        _ = await task.value
    }

    /// Photos load from the store first (a launch never waits on Google for them), and again after
    /// the refresh, which is what makes the refreshed contacts show.
    func testADueAccountIsRefreshedOnceAtStartThenPhotosReload() async throws {
        let s = try await store(usable: ["a"])
        let r = Refresher(store: s); let sleeps = Sleeps(); let p = photos(s)
        await run(loop(s, r, photos: p, sleeps: sleeps)) { await !sleeps.all.isEmpty }
        let calls = await r.calls
        XCTAssertEqual(calls, ["a"])
        // The last reload ran AFTER the refresh: it saw what the refresh wrote.
        XCTAssertEqual(p.names["ann-a@x.com"], "Ann a")
        XCTAssertEqual(p.publishCount, 2)
    }

    func testAnAccountRefreshedAnHourAgoIsNotRefreshedAndPhotosStillLoad() async throws {
        let s = try await store(usable: ["a"])
        try await stamp(s, "a", at: t0.addingTimeInterval(-hour))
        let r = Refresher(store: s); let sleeps = Sleeps(); let p = photos(s)
        await run(loop(s, r, photos: p, sleeps: sleeps)) { await !sleeps.all.isEmpty }
        let calls = await r.calls
        XCTAssertEqual(calls, [])
        // Launch still loads the book from the store.
        XCTAssertEqual(p.publishCount, 1)
        let all = await sleeps.all
        XCTAssertEqual(all, [5 * hour])
    }

    func testAnAccountWithoutUsableContactsIsSkipped() async throws {
        let s = try await store(usable: ["a"], off: ["b"], ungranted: ["c"])
        let r = Refresher(store: s); let sleeps = Sleeps()
        await run(loop(s, r, photos: nil, sleeps: sleeps)) { await !sleeps.all.isEmpty }
        let calls = await r.calls
        XCTAssertEqual(calls, ["a"])
    }

    func testAnAccountWhoseSignInExpiredIsSkipped() async throws {
        let s = try await store(usable: ["a", "b"])
        let r = Refresher(store: s); let sleeps = Sleeps()
        await run(loop(s, r, photos: nil, sleeps: sleeps, expired: ["a"])) { await !sleeps.all.isEmpty }
        let calls = await r.calls
        XCTAssertEqual(calls, ["b"])
    }

    /// One account's failure does not stop the next, and is retried next cycle, not every minute.
    func testOneAccountsFailureDoesNotStopAnothers() async throws {
        let s = try await store(usable: ["a", "b"])
        let r = Refresher(store: s, failing: ["a"]); let sleeps = Sleeps(); let p = photos(s)
        await run(loop(s, r, photos: p, sleeps: sleeps)) { await !sleeps.all.isEmpty }
        let calls = await r.calls
        XCTAssertEqual(calls, ["a", "b"])
        XCTAssertEqual(p.names["ann-b@x.com"], "Ann b")
        XCTAssertEqual(p.publishCount, 2)
        // The failed account is retried in 15 minutes (final review), not the full six hours.
        let all = await sleeps.all
        XCTAssertEqual(all, [15.0 * 60])
    }

    func testItSleepsUntilTheNextAccountIsDue() async throws {
        let s = try await store(usable: ["a", "b"])
        try await stamp(s, "a", at: t0.addingTimeInterval(-hour))
        try await stamp(s, "b", at: t0.addingTimeInterval(-5.5 * hour))
        let r = Refresher(store: s); let sleeps = Sleeps()
        await run(loop(s, r, photos: nil, sleeps: sleeps)) { await !sleeps.all.isEmpty }
        let all = await sleeps.all
        XCTAssertEqual(all, [0.5 * hour])
    }

    func testItSleepsAtLeastAMinuteAndAtMostTheInterval() async throws {
        let soon = try await store(usable: ["a"])
        try await stamp(soon, "a", at: t0.addingTimeInterval(-6 * hour + 10))
        let none = try await store(usable: [])
        for (s, expected) in [(soon, 60.0), (none, 6 * hour)] {
            let sleeps = Sleeps()
            await run(loop(s, Refresher(store: s), photos: nil, sleeps: sleeps)) { await !sleeps.all.isEmpty }
            let all = await sleeps.all
            XCTAssertEqual(all, [expected])
        }
    }

    /// When the clock passes the due time the account is refreshed again, and the photos with it.
    func testADueAccountIsRefreshedAgainOnTheNextCycle() async throws {
        let s = try await store(usable: ["a"])
        let clock = Clock(t0)
        let r = Refresher(store: s, clock: clock); let sleeps = Sleeps(); let p = photos(s)
        let l = ContactsLoop(store: s, refresher: r, photos: p,
                             sleep: { d in
                                 await sleeps.add(d)
                                 if await sleeps.all.count < 2 { clock.now = clock.now.addingTimeInterval(d); return }
                                 try await Task.sleep(for: .seconds(3600))
                             },
                             now: { clock.now }, signInExpired: { _ in false }, macEnabled: { false },
                             center: NotificationCenter(), holdsContactStore: false)
        await run(l) { await sleeps.all.count >= 2 }
        let calls = await r.calls
        XCTAssertEqual(calls, ["a", "a"])
        // At launch, then after each refresh.
        XCTAssertEqual(p.publishCount, 3)
    }

    /// Final review: a failed account is retried 15 minutes after its attempt, not six hours; and
    /// not sooner when another account wakes the loop first (a failure stamps nothing in the store,
    /// so only the loop's memory holds it back).
    func testAFailedAccountIsRetriedAfterFifteenMinutesAndNotSooner() async throws {
        let s = try await store(usable: ["a", "b"])
        let clock = Clock(t0)
        try await stamp(s, "b", at: t0.addingTimeInterval(-6 * hour + 5 * 60))
        let r = Refresher(store: s, failing: ["a"], clock: clock); let sleeps = Sleeps()
        let l = ContactsLoop(store: s, refresher: r, photos: nil,
                             sleep: { d in
                                 await sleeps.add(d)
                                 if await sleeps.all.count < 3 { clock.now = clock.now.addingTimeInterval(d); return }
                                 try await Task.sleep(for: .seconds(3600))
                             },
                             now: { clock.now }, signInExpired: { _ in false }, macEnabled: { false },
                             center: NotificationCenter(), holdsContactStore: false)
        await run(l) { await sleeps.all.count >= 3 }
        let calls = await r.calls
        // t0: a fails. t0+5m: b is due, a is not. t0+15m: a again.
        XCTAssertEqual(calls, ["a", "b", "a"])
        let all = await sleeps.all
        XCTAssertEqual(all, [5.0 * 60, 10.0 * 60, 15.0 * 60])
    }

    /// A successful refresh still waits the full interval, even after an earlier failure.
    func testASuccessAfterAFailureWaitsTheFullInterval() async throws {
        let s = try await store(usable: ["a"])
        let clock = Clock(t0)
        let r = FlakyRefresher(store: s, clock: clock); let sleeps = Sleeps()
        let l = ContactsLoop(store: s, refresher: r, photos: nil,
                             sleep: { d in
                                 await sleeps.add(d)
                                 if await sleeps.all.count < 2 { clock.now = clock.now.addingTimeInterval(d); return }
                                 try await Task.sleep(for: .seconds(3600))
                             },
                             now: { clock.now }, signInExpired: { _ in false }, macEnabled: { false },
                             center: NotificationCenter(), holdsContactStore: false)
        await run(l) { await sleeps.all.count >= 2 }
        let calls = await r.calls
        XCTAssertEqual(calls, 2)
        let all = await sleeps.all
        XCTAssertEqual(all, [15.0 * 60, 6 * hour])
    }

    /// Fails its first refresh, succeeds after.
    actor FlakyRefresher: ContactsRefreshing {
        let store: MailStore; let clock: Clock
        private(set) var calls = 0
        init(store: MailStore, clock: Clock) { self.store = store; self.clock = clock }
        func refresh(accountId: String) async throws {
            calls += 1
            if calls == 1 { throw Boom() }
            try await store.applyContacts(accountId: accountId, source: "contacts", people: [], full: true,
                                          syncToken: nil, at: clock.now)
        }
    }

    /// Final review item 2: an account removed (or whose Contacts stopped being usable) takes its
    /// photos with it at the next wake, even though no refresh ran.
    func testRemovingAnAccountThenAWakeReloadsAndItsPhotosGo() async throws {
        let s = try await store(usable: ["a", "b"])
        for (id, address) in [("a", "ann@x.com"), ("b", "bob@x.com")] {
            try await s.applyContacts(accountId: id, source: "contacts", people: [
                ContactPerson(resourceName: "people/\(id)", name: id, emails: [address],
                              photoURL: "https://lh3.googleusercontent.com/\(id).png", deleted: false)],
                full: true, syncToken: nil, at: t0.addingTimeInterval(-hour))
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cl-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let p = ContactPhotos(store: s, cache: ContactPhotoCache(directory: dir, fetcher: PNGFetcher()),
                              mac: NoMac(), macEnabled: { false })
        let r = Refresher(store: s); let sleeps = Sleeps()
        let l = loop(s, r, photos: p, sleeps: sleeps)
        let task = Task { await l.run() }
        let deadline = Date().addingTimeInterval(10)
        while await sleeps.all.isEmpty && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        await p.load("bob@x.com"); await p.load("ann@x.com")
        XCTAssertNotNil(p.images["bob@x.com"], "the fixture must draw b's photo")
        try await s.removeAccount(id: "b")
        l.wake()
        while await sleeps.all.count < 2 && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel(); _ = await task.value
        let calls = await r.calls
        XCTAssertEqual(calls, [], "nothing was due: only the account set can have reloaded")
        XCTAssertNil(p.images["bob@x.com"], "a removed account's photo stayed on screen")
        XCTAssertNil(p.names["bob@x.com"])
        XCTAssertNotNil(p.images["ann@x.com"])
    }

    /// And a cycle with the same accounts does not reload for nothing.
    func testAWakeWithTheSameAccountsDoesNotReload() async throws {
        let s = try await store(usable: ["a"])
        try await stamp(s, "a", at: t0.addingTimeInterval(-hour))
        let p = photos(s); let sleeps = Sleeps()
        let l = loop(s, Refresher(store: s), photos: p, sleeps: sleeps)
        let task = Task { await l.run() }
        let deadline = Date().addingTimeInterval(10)
        while await sleeps.all.isEmpty && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        l.wake()
        while await sleeps.all.count < 2 && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel(); _ = await task.value
        XCTAssertEqual(p.publishCount, 1)
    }

    private struct PNGFetcher: PhotoFetching {
        func data(for url: URL) async throws -> Data {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                       samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            return rep.representation(using: .png, properties: [:])!
        }
    }

    func testCancellationEndsRun() async throws {
        let s = try await store(usable: ["a"])
        let sleeps = Sleeps()
        let l = ContactsLoop(store: s, refresher: Refresher(store: s), photos: nil,
                             sleep: { d in await sleeps.add(d); try await Task.sleep(for: .seconds(3600)) },
                             now: { Date() }, signInExpired: { _ in false }, macEnabled: { false },
                             center: NotificationCenter(), holdsContactStore: false)
        let ended = expectation(description: "run returned")
        let task = Task { await l.run(); ended.fulfill() }
        let deadline = Date().addingTimeInterval(10)
        while await sleeps.all.isEmpty && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        await fulfillment(of: [ended], timeout: 2)
    }

    /// Switching Contacts on refreshes that account at once and reloads; off only reloads.
    func testTheContactsSwitchRefreshesOnAndReloadsOff() async throws {
        let s = try await store(usable: ["a"])
        let r = Refresher(store: s); let p = photos(s)
        let l = loop(s, r, photos: p, sleeps: Sleeps())
        await l.contactsSwitched(accountId: "a", on: true)
        let calls = await r.calls
        XCTAssertEqual(calls, ["a"])
        XCTAssertEqual(p.names["ann-a@x.com"], "Ann a")
        try await s.setService(id: "a", .contacts, enabled: false)
        await l.contactsSwitched(accountId: "a", on: false)
        let after = await r.calls
        XCTAssertEqual(after, ["a"])
        XCTAssertNil(p.names["ann-a@x.com"], "photos stayed after Contacts went off")
        XCTAssertEqual(p.publishCount, 2)
    }

    /// The Mac's Contacts changing reloads the photos once, after a quiet spell, while Mac contacts
    /// are on; and the "Contacts on this Mac" switch reloads either way.
    func testMacContactsChangesReloadPhotosOncePerBurst() async throws {
        for (name, macOn, reloads) in [(Notification.Name.CNContactStoreDidChange, true, 2),
                                       (.CNContactStoreDidChange, false, 1),
                                       (MacContactsSetting.didChange, false, 2)] {
            let s = try await store(usable: [])
            let p = photos(s); let center = NotificationCenter()
            let l = ContactsLoop(store: s, refresher: Refresher(store: s), photos: p,
                                 sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
                                 now: { Date() }, signInExpired: { _ in false }, macEnabled: { macOn },
                                 center: center, macDebounce: 0.3, holdsContactStore: false)   // 0.05 split a burst on a slow runner
            let task = Task { await l.run() }
            let deadline = Date().addingTimeInterval(10)
            while p.publishCount < 1 && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
            for _ in 0..<3 { center.post(name: name, object: nil) }
            while p.publishCount < reloads && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
            // Long enough for a second debounce to have fired, had the burst made two.
            try? await Task.sleep(for: .milliseconds(700))
            task.cancel(); _ = await task.value
            XCTAssertEqual(p.publishCount, reloads, "\(name.rawValue) macOn=\(macOn)")
        }
    }

    /// Fix round 1: an account added (or signed in again) is refreshed at once, not at the next due
    /// time. The clock does not move: only the wake can have caused the refresh.
    func testAWakeDuringTheSleepRunsACycleAtOnce() async throws {
        let s = try await store(usable: ["a"])
        try await stamp(s, "a", at: t0.addingTimeInterval(-hour))
        let r = Refresher(store: s); let sleeps = Sleeps()
        let l = loop(s, r, photos: nil, sleeps: sleeps)
        let task = Task { await l.run() }
        let deadline = Date().addingTimeInterval(10)
        while await sleeps.all.isEmpty && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        try await s.upsertAccount(Account(id: "b", email: "b@x.com", sortIndex: 1,
                                          enabledServices: "contacts", grantedScopes: granted))
        l.wake()
        while await sleeps.all.count < 2 && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel(); _ = await task.value
        let calls = await r.calls
        XCTAssertEqual(calls, ["b"])
        let all = await sleeps.all
        XCTAssertEqual(all, [5 * hour, 5 * hour])
    }

    /// A wake while a cycle is refreshing runs the next cycle after it, never a second alongside.
    func testAWakeDuringACycleDoesNotStartASecondCycle() async throws {
        let s = try await store(usable: ["a"])
        let r = GatedRefresher(); let sleeps = Sleeps()
        let l = ContactsLoop(store: s, refresher: r, photos: nil,
                             sleep: { d in await sleeps.add(d); try await Task.sleep(for: .seconds(3600)) },
                             now: { self.t0 }, signInExpired: { _ in false }, macEnabled: { false },
                             center: NotificationCenter(), holdsContactStore: false)
        let task = Task { await l.run() }
        let deadline = Date().addingTimeInterval(10)
        while await r.calls.isEmpty && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        l.wake()
        try? await Task.sleep(for: .milliseconds(50))
        let during = await r.calls
        XCTAssertEqual(during, ["a"], "a second cycle started alongside the first")
        await r.release()
        while await sleeps.all.isEmpty && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel(); _ = await task.value
        let maxConcurrent = await r.maxConcurrent
        XCTAssertEqual(maxConcurrent, 1)
        // The wake's cycle ran after: the gated refresh stamped nothing and the wake forgot the
        // attempt, so it refreshed `a` once more, after the first had finished.
        let calls = await r.calls
        XCTAssertEqual(calls, ["a", "a"])
    }

    /// Fix round 1: switching Contacts on for an account whose sign-in expired does not call Google.
    func testTheSwitchDoesNotRefreshAnAccountWhoseSignInExpired() async throws {
        let s = try await store(usable: ["a"])
        let r = Refresher(store: s); let p = photos(s)
        let l = loop(s, r, photos: p, sleeps: Sleeps(), expired: ["a"])
        await l.contactsSwitched(accountId: "a", on: true)
        let calls = await r.calls
        XCTAssertEqual(calls, [])
        XCTAssertEqual(p.publishCount, 1)
    }

    /// Fix round 1: a switch arriving while the cycle refreshes the same account is not doubled.
    func testASwitchDuringTheSameAccountsRefreshIsSkipped() async throws {
        let s = try await store(usable: ["a"])
        let r = GatedRefresher()
        let l = ContactsLoop(store: s, refresher: r, photos: nil,
                             sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
                             now: { self.t0 }, signInExpired: { _ in false }, macEnabled: { false },
                             center: NotificationCenter(), holdsContactStore: false)
        let task = Task { await l.run() }
        let deadline = Date().addingTimeInterval(10)
        while await r.calls.isEmpty && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        // In a task, so a broken guard (a second refresh, held at the gate) fails rather than hangs.
        let switched = Task { await l.contactsSwitched(accountId: "a", on: true) }
        try? await Task.sleep(for: .milliseconds(50))
        let calls = await r.calls
        XCTAssertEqual(calls, ["a"])
        await r.release()
        _ = await switched.value
        task.cancel(); _ = await task.value
        let maxConcurrent = await r.maxConcurrent
        XCTAssertEqual(maxConcurrent, 1)
    }
}

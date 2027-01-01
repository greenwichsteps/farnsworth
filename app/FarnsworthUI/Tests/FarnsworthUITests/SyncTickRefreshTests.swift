import XCTest
import GRDB
@testable import FarnsworthUI
import MailStore

/// What a sync tick must still show on the tick it lands (overnight perf P5).
///
/// The tick used to reload the pane, the badges and the list unconditionally, every 15 s. It now skips
/// all of it when the store has not changed, so each kind of real change is pinned here: it has to
/// reach the UI on the SAME tick, whatever path wrote it. Two accounts throughout, because the
/// second account's change is the one a default-account fixture could not see.
@MainActor
final class SyncTickRefreshTests: XCTestCase {
    static let other = "acct2"
    let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")

    /// A delta that writes what the test hands it (mail landing from Gmail) and reports what it is told.
    actor ScriptedSync: MailSyncing {
        let store: MailStore
        var next: (@Sendable (MailStore) async throws -> Void)?
        var failures: [AccountSyncFailure] = []
        var labelsOnReconcile: [Label] = []
        init(store: MailStore) { self.store = store }
        func setNext(_ body: @escaping @Sendable (MailStore) async throws -> Void) { next = body }
        func setFailures(_ f: [AccountSyncFailure]) { failures = f }
        func setLabelsOnReconcile(_ l: [Label]) { labelsOnReconcile = l }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
        func delta() async -> [AccountSyncFailure] {
            if let body = next { next = nil; try? await body(store) }
            // The cursor, written on every tick as the engine used to, changed or not.
            try? await store.setHistoryId("h", accountId: Account.migratedID)
            return failures
        }
        func reconcileLabels() async -> [AccountSyncFailure] {
            if !labelsOnReconcile.isEmpty { try? await store.upsertLabels(labelsOnReconcile) }
            return []
        }
    }

    @MainActor final class BadgeSpy: Notifying {
        private(set) var badges: [Int] = []
        private(set) var alerts: [NewMailAlert] = []
        /// Asked at each badge, so a test can see what the list held when the counts landed.
        var probe: (() -> Bool)?
        private(set) var probed: [Bool] = []
        func notify(_ alerts: [NewMailAlert]) async { self.alerts += alerts }
        func setBadge(_ count: Int) {
            badges.append(count)
            if let probe { probed.append(probe()) }
        }
    }

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ d: Date) { value = d }
        var now: Date { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ d: Date) { lock.lock(); value = d; lock.unlock() }
    }

    /// Counts the SELECTs the store runs, so a skipped tick can be shown to read nothing.
    final class ReadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func hit(_ sql: String) {
            guard sql.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("SELECT")
                    || sql.uppercased().hasPrefix("WITH") else { return }
            lock.lock(); n += 1; lock.unlock()
        }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    struct Rig {
        let store: MailStore
        let c: MailboxCoordinator
        let sync: ScriptedSync
        let spy: BadgeSpy
        let clock: Clock
        let reads: ReadCounter
    }

    private func message(_ s: MailStore, _ id: String, account: String = Account.migratedID, at seconds: TimeInterval,
                         labels: [String]) async throws {
        try await s.upsertThreads([Thread(id: "t-\(id)", accountId: account)])
        try await s.upsertMessages([Message(id: id, threadId: "t-\(id)", sender: "Ada <ada@x.com>", subject: "S \(id)",
                                            snippet: "hi", internalDate: Date(timeIntervalSince1970: seconds),
                                            accountId: account)])
        try await s.upsertMessageLabels(labels.map { MessageLabel(messageId: id, labelId: $0, accountId: account) })
    }

    private func rig(now: Date = Date(timeIntervalSince1970: 1_000_000),
                     notificationDefaults: NotificationDefaults = .transient()) async throws -> Rig {
        let reads = ReadCounter()
        var config = Configuration()
        config.prepareDatabase { db in
            db.trace(options: .statement) { event in reads.hit(event.expandedDescription) }
        }
        let s = try MailStore(DatabaseQueue(configuration: config))
        try await s.upsertAccount(Account(id: Self.other, email: "two@x.com", sortIndex: 1))
        for account in [Account.migratedID, Self.other] {
            try await s.upsertLabels(["INBOX", "UNREAD", "STARRED", "TRASH"].map {
                Label(id: $0, name: $0, type: "system", accountId: account)
            } + [Label(id: "Label_1", name: "Travel", type: "user", accountId: account)])
        }
        try await message(s, "a", at: 500, labels: ["INBOX", "UNREAD"])
        try await message(s, "b", account: Self.other, at: 600, labels: ["INBOX"])
        let sync = ScriptedSync(store: s)
        let spy = BadgeSpy()
        let clock = Clock(now)
        let c = MailboxCoordinator(store: s, sync: sync, notifications: spy, scopeDefaults: .transient(),
                                   notificationDefaults: notificationDefaults, now: { clock.now })
        c.markReadSetting = .manually
        await c.start()
        await c.select(item: inbox)
        await c.syncNow(reconcilingLabels: false)   // settle: the first tick after start is a full one
        return Rig(store: s, c: c, sync: sync, spy: spy, clock: clock, reads: reads)
    }

    /// Whether `body` made the store answer any read: a refresh of the pane, badges or list reads it,
    /// and a skipped tick reads nothing. (Observation cannot tell: an equal reassignment notifies no one.)
    private func readTheStore(_ r: Rig, during body: () async -> Void) async -> Bool {
        let before = r.reads.count
        await body()
        return r.reads.count > before
    }

    private func row(_ r: Rig, _ id: String, account: String = Account.migratedID) -> MailRow? {
        r.c.list.rowsByID[.thread(account: account, id: "t-\(id)")]
    }

    // MARK: - The Dock badge with no mailbox window (founder, 2026-12-20)

    /// With no mailbox window open nothing syncs, so the number would go stale: it clears when the last
    /// window closes.
    func testClosingTheLastMailboxWindowClearsTheDockBadge() async throws {
        let r = try await rig()
        r.c.mailboxWindows = MailboxWindowCount()
        r.c.syncStarted()
        XCTAssertEqual(r.spy.badges.last, 1, "precondition: one unread in the Inbox")
        r.c.syncStopped()
        XCTAssertEqual(r.spy.badges.last, 0, "the Dock kept a number nothing would update")
    }

    /// Each window has its own session, so the count is the whole app's: closing one window while
    /// another is open leaves the badge, which the open window's idle ticks would never put back.
    func testClosingOneOfTwoWindowsKeepsTheDockBadge() async throws {
        let one = try await rig(), two = try await rig()
        let windows = MailboxWindowCount()
        one.c.mailboxWindows = windows
        two.c.mailboxWindows = windows
        one.c.syncStarted()
        two.c.syncStarted()
        two.c.syncStopped()
        XCTAssertNotEqual(two.spy.badges.last, 0, "closing one of two windows cleared the badge")
        XCTAssertNotEqual(one.spy.badges.last, 0)
        one.c.syncStopped()
        XCTAssertEqual(one.spy.badges.last, 0, "the last window closing left the badge")
    }

    /// A window opening again on the same session shows the number at once, even before a tick that
    /// changes anything (an idle tick does not refresh the counts).
    func testAWindowOpeningAgainShowsTheBadgeAgain() async throws {
        let r = try await rig()
        r.c.mailboxWindows = MailboxWindowCount()
        r.c.syncStarted()
        r.c.syncStopped()
        XCTAssertEqual(r.spy.badges.last, 0)
        r.c.syncStarted()
        XCTAssertEqual(r.spy.badges.last, 1, "the reopened window left the badge cleared")
    }

    // MARK: - Every real change reaches the UI on the tick it lands

    func testNewMailIsListedAndBadgedOnTheSameTick() async throws {
        let r = try await rig()
        XCTAssertEqual(r.c.sidebar.unread["INBOX"], 1)
        await r.sync.setNext { s in
            try await s.upsertThreads([Thread(id: "t-n")])
            try await s.upsertMessages([Message(id: "n", threadId: "t-n", sender: "B <b@x.com>", subject: "New",
                                                snippet: "x", internalDate: Date(timeIntervalSince1970: 900))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "n", labelId: "INBOX"),
                                             MessageLabel(messageId: "n", labelId: "UNREAD")])
        }
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertNotNil(row(r, "n"), "new mail was not listed on the tick that stored it")
        XCTAssertEqual(r.c.sidebar.unread["INBOX"], 2)
        XCTAssertEqual(r.spy.badges.last, 2)
    }

    func testNewMailInTheSecondAccountIsListedOnTheSameTick() async throws {
        let r = try await rig()
        await r.sync.setNext { s in
            try await s.upsertThreads([Thread(id: "t-n2", accountId: Self.other)])
            try await s.upsertMessages([Message(id: "n2", threadId: "t-n2", sender: "B <b@x.com>", subject: "New",
                                                snippet: "x", internalDate: Date(timeIntervalSince1970: 950),
                                                accountId: Self.other)])
            try await s.upsertMessageLabels([MessageLabel(messageId: "n2", labelId: "INBOX", accountId: Self.other),
                                             MessageLabel(messageId: "n2", labelId: "UNREAD", accountId: Self.other)])
        }
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertNotNil(row(r, "n2", account: Self.other))
        XCTAssertEqual(r.c.sidebar.unread["INBOX"], 2)
    }

    func testMailArchivedElsewhereLeavesOnTheSameTick() async throws {
        let r = try await rig()
        XCTAssertNotNil(row(r, "b", account: Self.other))
        await r.sync.setNext { s in
            try await s.replaceMessageLabels(forMessageIDs: ["b"], with: [], accountId: Self.other)
        }
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertNil(row(r, "b", account: Self.other), "mail archived on the phone stayed listed")
    }

    func testMailReadElsewhereUpdatesTheRowAndTheBadgeOnTheSameTick() async throws {
        let r = try await rig()
        XCTAssertEqual(row(r, "a")?.isUnread, true)
        await r.sync.setNext { s in
            try await s.replaceMessageLabels(forMessageIDs: ["a"], with: [MessageLabel(messageId: "a", labelId: "INBOX")])
        }
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertEqual(row(r, "a")?.isUnread, false)
        XCTAssertEqual(r.c.sidebar.unread["INBOX"] ?? 0, 0)
        XCTAssertEqual(r.spy.badges.last, 0, "the Dock badge did not fall when mail was read elsewhere")
    }

    func testMailStarredElsewhereShowsOnTheSameTick() async throws {
        let r = try await rig()
        await r.sync.setNext { s in
            try await s.upsertMessageLabels([MessageLabel(messageId: "b", labelId: "STARRED", accountId: Self.other)])
        }
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertEqual(row(r, "b", account: Self.other)?.isStarred, true)
    }

    func testMailLabelledElsewhereShowsItsChipOnTheSameTick() async throws {
        let r = try await rig()
        await r.sync.setNext { s in
            try await s.upsertMessageLabels([MessageLabel(messageId: "a", labelId: "Label_1")])
        }
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertTrue(row(r, "a")?.chips.contains { $0.name == "Travel" } == true)
        let travel = r.c.sidebar.userLabels.first { $0.account == Account.migratedID && $0.labelID == "Label_1" }
        XCTAssertEqual(travel.map { r.c.sidebar.unreadCount(for: $0) }, 1)
    }

    func testALabelMadeInGmailAppearsInTheSidebarOnTheSameTick() async throws {
        let r = try await rig()
        await r.sync.setLabelsOnReconcile([Label(id: "Label_9", name: "Receipts", type: "user", accountId: Self.other)])
        await r.c.syncNow(reconcilingLabels: true)
        XCTAssertTrue(r.c.sidebar.userLabels.contains { $0.account == Self.other && $0.labelID == "Label_9" })
    }

    /// A reply landing in the OPEN conversation, body and all, is drawn in the pane on the tick it
    /// lands. (A late body for a message already shown is not the tick's job, before P5 or since:
    /// `fillBodies` renders it, and `refreshMessages` rebuilds only when the message ids change.)
    func testAReplyWithItsBodyLandingInTheOpenConversationIsDrawnOnTheSameTick() async throws {
        let r = try await rig()
        await r.c.select(.thread(account: Account.migratedID, id: "t-a"))
        XCTAssertEqual(r.c.reading.messages.map(\.id), ["a"])
        await r.sync.setNext { s in
            try await s.upsertMessages([Message(id: "a2", threadId: "t-a", sender: "Bo <bo@x.com>", subject: "Re",
                                                snippet: "reply", internalDate: Date(timeIntervalSince1970: 800))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "a2", labelId: "INBOX")])
            try await s.setBody(MessageBody(messageId: "a2", html: nil, plain: "the reply text"), messageID: "a2")
        }
        await r.c.syncNow(reconcilingLabels: false)
        let reply = try XCTUnwrap(r.c.reading.messages.first { $0.id == "a2" }, "the reply never reached the pane")
        guard case .plain(let visible, _) = reply.body else { return XCTFail("body not drawn: \(reply.body)") }
        XCTAssertTrue(visible.contains("the reply text"))
    }

    func testSignInExpiryShowsAndClearsOnTheSameTick() async throws {
        let r = try await rig()
        await r.sync.setFailures([AccountSyncFailure(accountId: Self.other, email: "two@x.com", message: "expired",
                                                     needsSignIn: true)])
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertEqual(r.c.syncFailures.map(\.accountId), [Self.other])
        XCTAssertEqual(r.c.syncFailures.first?.needsSignIn, true)
        await r.sync.setFailures([])
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertTrue(r.c.syncFailures.isEmpty, "a cleared sign-in failure outlived its tick")
    }

    /// Writes made BETWEEN ticks (a flush's revert, the backfill, a search ingest) are shown by the
    /// next tick, as they were when every tick reloaded.
    func testAWriteBetweenTicksReachesTheNextTick() async throws {
        let r = try await rig()
        // As the backfill or a flush's revert writes: straight to the store, no coordinator involved.
        try await r.store.replaceMessageLabels(forMessageIDs: ["a"], with: [MessageLabel(messageId: "a", labelId: "UNREAD")])
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertNil(row(r, "a"), "a write made between ticks never reached the list")
    }

    /// The list's dates are relative ("10:42" today, a date after midnight), so a day boundary is a
    /// change even though the store did not move.
    func testTheListReloadsAcrossMidnightWithNothingChanged() async throws {
        let cal = Calendar.current
        let evening = cal.date(bySettingHour: 23, minute: 59, second: 50, of: Date(timeIntervalSince1970: 1_000_000))!
        let r = try await rig(now: evening)
        try await message(r.store, "today", at: evening.addingTimeInterval(-3_600).timeIntervalSince1970,
                          labels: ["INBOX"])
        await r.c.syncNow(reconcilingLabels: false)
        let before = try XCTUnwrap(row(r, "today")?.date)
        XCTAssertEqual(before, RelativeDate.format(evening.addingTimeInterval(-3_600), now: evening),
                       "the row should show a time today")
        r.clock.set(evening.addingTimeInterval(20))   // 00:00:10 the next day, nothing else changed
        await r.c.syncNow(reconcilingLabels: false)
        let after = try XCTUnwrap(row(r, "today")?.date)
        XCTAssertNotEqual(after, before, "the row's date did not roll over at midnight")
        XCTAssertEqual(after, RelativeDate.format(evening.addingTimeInterval(-3_600), now: evening.addingTimeInterval(20)))
    }

    /// The 12/24-hour setting, the region or the time zone changed: no store change, no new day, but
    /// every row's date string is built differently, so the next tick reloads (RelativeDate's
    /// 2026-09-21 behaviour). The same formats again is idle.
    func testAChangedDateFormatReloadsOnTheNextTick() async throws {
        let r = try await rig()
        let reads = r.reads.count
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertEqual(r.reads.count, reads, "precondition: an idle tick")
        r.c.dateFormatFingerprint = { "en_GB|HH:mm d MMM y|Europe/London" }
        let badges = r.spy.badges.count
        let reloaded = await readTheStore(r) { await r.c.syncNow(reconcilingLabels: false) }
        XCTAssertTrue(reloaded, "a changed date format did not reload the list")
        XCTAssertGreaterThan(r.spy.badges.count, badges)
        let again = await readTheStore(r) { await r.c.syncNow(reconcilingLabels: false) }
        XCTAssertFalse(again, "the same formats again should be idle")
    }

    /// The net: every `idleTicksBetweenSafetyRefreshes`th idle tick refreshes anyway, so a read that
    /// failed and was swallowed is repaired as it was when every tick reloaded.
    func testEveryTwentiethIdleTickRefreshesAnyway() async throws {
        let r = try await rig()
        let n = MailboxCoordinator.idleTicksBetweenSafetyRefreshes
        XCTAssertEqual(n, 20)
        let reads = r.reads.count
        for _ in 1..<n { await r.c.syncNow(reconcilingLabels: false) }
        XCTAssertEqual(r.reads.count, reads, "an idle tick before the net refreshed")
        let badges = r.spy.badges.count
        let netted = await readTheStore(r) { await r.c.syncNow(reconcilingLabels: false) }
        XCTAssertTrue(netted, "the \(n)th idle tick did not refresh")
        XCTAssertGreaterThan(r.spy.badges.count, badges)
        let next = await readTheStore(r) { await r.c.syncNow(reconcilingLabels: false) }
        XCTAssertFalse(next, "the count did not start over after the net")
    }

    /// Under the All filter: a row carried past the loaded page only while selected leaves once the
    /// selection moves off it, on the next tick, though nothing in the store changed.
    func testACarriedRowLeavesOnTheTickAfterTheSelectionMovesOff() async throws {
        let r = try await rig()
        // Enough newer Inbox mail that "a" (the oldest) falls past the first page.
        try await r.store.upsertThreads((0..<MailListModel.pageSize).map { Thread(id: "t-p\($0)") })
        try await r.store.upsertMessages((0..<MailListModel.pageSize).map {
            Message(id: "p\($0)", threadId: "t-p\($0)", sender: "P <p@x.com>", subject: "P",
                    snippet: "p", internalDate: Date(timeIntervalSince1970: 10_000 + Double($0)))
        })
        try await r.store.upsertMessageLabels((0..<MailListModel.pageSize).map {
            MessageLabel(messageId: "p\($0)", labelId: "INBOX")
        })
        let a = MailTarget.thread(account: Account.migratedID, id: "t-a")
        r.c.selectFromList([a])
        r.c.list.carried = [a]
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertNotNil(r.c.list.rowsByID[a], "precondition: the selected row is carried past the page")
        r.c.selectFromList([.thread(account: Account.migratedID, id: "t-p0")])
        XCTAssertTrue(r.c.list.carried.isEmpty)
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertNil(r.c.list.rowsByID[a], "a carried row stayed after the selection moved off it")
    }

    /// Under Unread Only the row being read is kept although read; it leaves once the selection moves
    /// on (`ListFilter.keeps`). The next tick is what removed it, with or without a store change.
    func testUnderUnreadOnlyAReadRowLeavesOnTheTickAfterTheSelectionMovesOn() async throws {
        let r = try await rig()
        try await message(r.store, "c", at: 700, labels: ["INBOX", "UNREAD"])
        await r.c.syncNow(reconcilingLabels: false)
        await r.c.setListFilter(.unread)
        let a = MailTarget.thread(account: Account.migratedID, id: "t-a")
        let cRow = MailTarget.thread(account: Account.migratedID, id: "t-c")
        r.c.selectFromList([a])
        try await r.store.replaceMessageLabels(forMessageIDs: ["a"], with: [MessageLabel(messageId: "a", labelId: "INBOX")])
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertNotNil(r.c.list.rowsByID[a], "the row being read left from under the reader")
        r.c.selectFromList([cRow])
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertNil(r.c.list.rowsByID[a], "a read row stayed under Unread Only after the selection moved on")
    }

    // MARK: - A tick with nothing new does nothing

    /// The point of P5. With a conversation open, an idle tick used to reload the pane, the badges and
    /// the list: dozens of reads and one unread count per account, every 15 s. Now it reads nothing.
    func testANoChangeTickReadsNothingAndReloadsNothing() async throws {
        let r = try await rig()
        await r.c.select(.thread(account: Account.migratedID, id: "t-a"))
        XCTAssertFalse(r.c.reading.messages.isEmpty, "nothing open, so the pane half proves nothing")
        await r.c.syncNow(reconcilingLabels: false)
        // What the open started in the background (neighbours' bodies, then building them ahead) is the
        // open's reading, not the tick's.
        await r.c.bodyPrefetch?.value
        let reads = r.reads.count, badges = r.spy.badges.count
        for _ in 0..<3 { await r.c.syncNow(reconcilingLabels: false) }
        XCTAssertEqual(r.reads.count, reads, "an idle tick still read the store")
        XCTAssertEqual(r.spy.badges.count, badges, "an idle tick still refreshed the badges")
    }

    /// A notification setting changed on an IDLE tick still dates from then. Were it noticed only on
    /// the next tick that brought mail, its floor would postdate that mail and silence it.
    func testASettingChangedOnAnIdleTickDoesNotSilenceTheNextArrival() async throws {
        let defaults = NotificationDefaults.transient()
        defaults.set(.none, for: Account.migratedID)
        let r = try await rig(notificationDefaults: defaults)
        defaults.set(.inbox, for: Account.migratedID)
        r.clock.set(Date(timeIntervalSince1970: 1_000_100))
        await r.c.syncNow(reconcilingLabels: false)            // idle: the change is seen now
        r.clock.set(Date(timeIntervalSince1970: 1_000_300))
        await r.sync.setNext { s in
            try await s.upsertThreads([Thread(id: "t-late")])
            try await s.upsertMessages([Message(id: "late", threadId: "t-late", sender: "B <b@x.com>", subject: "Late",
                                                snippet: "x", internalDate: Date(timeIntervalSince1970: 1_000_200))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "late", labelId: "INBOX"),
                                             MessageLabel(messageId: "late", labelId: "UNREAD")])
        }
        await r.c.syncNow(reconcilingLabels: false)
        for _ in 0..<2000 where r.spy.alerts.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(r.spy.alerts.map(\.messageID), ["late"])
    }

    // MARK: - Order on a tick (main's), and at start (list first, P5 part 2)

    /// The founder's 2026-09-23 rule, kept by P5: on a tick everything that suspends, the badge
    /// included, runs BEFORE the list's rows change, and `reloadList()` is the last await.
    func testOnATickTheBadgeIsCountedBeforeTheRowsChange() async throws {
        let r = try await rig()
        let target = MailTarget.thread(account: Self.other, id: "t-n3")
        r.spy.probe = { [c = r.c] in c.list.rowsByID[target] != nil }
        await r.sync.setNext { s in
            try await s.upsertThreads([Thread(id: "t-n3", accountId: Self.other)])
            try await s.upsertMessages([Message(id: "n3", threadId: "t-n3", sender: "B <b@x.com>", subject: "New",
                                                snippet: "x", internalDate: Date(timeIntervalSince1970: 990),
                                                accountId: Self.other)])
            try await s.upsertMessageLabels([MessageLabel(messageId: "n3", labelId: "INBOX", accountId: Self.other),
                                             MessageLabel(messageId: "n3", labelId: "UNREAD", accountId: Self.other)])
        }
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertEqual(r.spy.probed, [false], "the badge was counted after the rows changed")
        XCTAssertNotNil(r.c.list.rowsByID[target])
        XCTAssertEqual(r.c.sidebar.unread["INBOX"], 2)
        XCTAssertEqual(r.spy.badges.last, 2)
    }

    /// A label renamed in Gmail re-points the selected label on the same tick, and the list keeps its rows.
    func testALabelRenamedInGmailKeepsItsSelectionAndRowsOnTheSameTick() async throws {
        let r = try await rig()
        try await r.store.upsertMessageLabels([MessageLabel(messageId: "b", labelId: "Label_1", accountId: Self.other)])
        await r.c.syncNow(reconcilingLabels: false)
        let travel = try XCTUnwrap(r.c.sidebar.userLabels.first { $0.account == Self.other && $0.labelID == "Label_1" })
        await r.c.select(item: .userLabel(travel))
        await r.sync.setNext { s in
            try await s.upsertLabels([Label(id: "Label_1", name: "Trips", type: "user", accountId: Self.other)])
        }
        await r.c.syncNow(reconcilingLabels: false)
        guard case .userLabel(let now)? = r.c.selection else { return XCTFail("the label selection was lost") }
        XCTAssertEqual(now.name, "Trips")
        XCTAssertEqual(r.c.list.rows.map(\.id), [.thread(account: Self.other, id: "t-b")])
    }

    func testStartListsTheFirstMailboxBeforeCountingItsBadges() async throws {
        let r = try await rig()   // its own coordinator is already started; this one is fresh
        let spy = BadgeSpy()
        let c = MailboxCoordinator(store: r.store, sync: r.sync, notifications: spy, scopeDefaults: .transient(),
                                   notificationDefaults: .transient())
        var atListReady: (rows: Int, badges: Int)?
        await c.start(listReady: { atListReady = (c.list.rows.count, spy.badges.count) })
        XCTAssertEqual(atListReady?.rows, 2, "listReady came before the first mailbox was listed")
        XCTAssertEqual(atListReady?.badges, 0, "listReady waited for the unread counts")
        XCTAssertEqual(c.sidebar.unread["INBOX"], 1, "start() must still count before it returns")
        XCTAssertEqual(spy.badges, [1])
    }

    // MARK: - start() runs once (P5 part 3)

    /// Launch ran `start()` twice (the session, then RootView), and the second run reset the selection:
    /// a click in the first second or two was wiped.
    func testASecondStartKeepsTheSelectionAndReadsNothing() async throws {
        let r = try await rig()
        let a = MailTarget.thread(account: Account.migratedID, id: "t-a")
        await r.c.select(item: .allMail)
        await r.c.select(a)
        XCTAssertFalse(r.c.reading.messages.isEmpty)
        await r.c.bodyPrefetch?.value   // the open's own background reading (see above)
        let reads = r.reads.count
        await r.c.start()
        XCTAssertEqual(r.c.selection, .allMail, "a second start() moved the mailbox")
        XCTAssertEqual(r.c.selectedTargets, [a], "a second start() wiped the selection")
        XCTAssertFalse(r.c.reading.messages.isEmpty, "a second start() cleared the pane")
        XCTAssertEqual(r.reads.count, reads, "a second start() read the store again")
    }

    // MARK: - A cancelled sync shows nothing and claims nothing (live, 2026-10-16)

    /// Live: switching between apps cancelled a sync mid-flight. The delta reported the cancellation as
    /// "Could not sync 2 accounts", and the reloads that followed ran in the cancelled task, where every
    /// store read throws: the sidebar lost all its mailboxes and the Inbox showed 0 rows. The tick also
    /// marked that empty display as current, so idle ticks left it there until the safety refresh.
    func testACancelledSyncLeavesTheSidebarTheListAndTheStatusAlone() async throws {
        let r = try await rig()
        let sectionsBefore = r.c.sidebar.sections.count
        XCTAssertGreaterThan(sectionsBefore, 0)
        XCTAssertNotNil(row(r, "a"))
        // A change is waiting, so this tick would reload rather than skip as idle.
        try await message(r.store, "n", at: 900, labels: ["INBOX"])
        await r.sync.setFailures([AccountSyncFailure(accountId: Account.migratedID, email: nil,
                                                     message: "CancellationError", needsSignIn: false)])
        let c = r.c
        let t = Task { await c.syncNow(reconcilingLabels: false) }
        t.cancel()
        await t.value

        XCTAssertEqual(r.c.syncFailures, [], "a cancelled sync was reported as a failure")
        XCTAssertEqual(r.c.sidebar.sections.count, sectionsBefore, "a cancelled sync emptied the sidebar")
        XCTAssertNotNil(row(r, "a"), "a cancelled sync emptied the list")

        // And it did not mark the display current: the next real tick shows the waiting change.
        await r.sync.setFailures([])
        await r.c.syncNow(reconcilingLabels: false)
        XCTAssertNotNil(row(r, "n"), "the change that was waiting never reached the list")
    }
}

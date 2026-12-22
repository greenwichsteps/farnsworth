import XCTest
@testable import FarnsworthUI
import MailStore

/// Review 2026-12-18, 5 #2: clicking a closed-app banner opens its message, or failing that its account's
/// Inbox, with the app closed, running with no window, or running with one.
@MainActor
final class BannerClickTests: XCTestCase {
    private typealias N = NewMailNotificationTests
    private let a = Account.migratedID
    private let b = "second"

    /// A sync that brings a closed-app banner's message in, as the launch delta does.
    private actor Bringing: MailSyncing {
        let store: MailStore
        let message: MessageRef?
        let gate: Duration
        private(set) var deltas = 0
        init(_ store: MailStore, _ message: MessageRef?, gate: Duration = .zero) {
            self.store = store; self.message = message; self.gate = gate
        }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
        func reconcileLabels() async -> [AccountSyncFailure] { [] }
        func delta() async -> [AccountSyncFailure] {
            deltas += 1
            try? await Task.sleep(for: gate)
            if let message { try? await BannerClickTests.arrive(store, message.id, account: message.accountId) }
            return []
        }
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        for (i, account) in [a, b].enumerated() {
            try await s.upsertAccount(Account(id: account, email: "\(account)@x.com", sortIndex: i))
            try await s.upsertLabels(["INBOX", "UNREAD", "TRASH", "SPAM"].map {
                Label(id: $0, name: $0, type: "system", accountId: account)
            })
            try await Self.arrive(s, "old", account: account)
        }
        return s
    }

    private nonisolated static func arrive(_ s: MailStore, _ id: String, account: String) async throws {
        try await s.upsertThreads([Thread(id: "t-\(id)", accountId: account)])
        try await s.upsertMessages([Message(id: id, threadId: "t-\(id)", sender: "Ada <ada@x.com>", subject: id,
                                            internalDate: Date(timeIntervalSince1970: 2_000), accountId: account)])
        try await s.upsertMessageLabels(["INBOX", "UNREAD"].map { MessageLabel(messageId: id, labelId: $0, accountId: account) })
    }

    private func coordinator(_ s: MailStore, _ sync: any MailSyncing = N.TestSync(),
                             pauses: FocusPauseDefaults = .transient()) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, flush: N.FakeFlush(), sync: sync, scopeDefaults: .transient(),
                                   notificationDefaults: .transient(), focusPauseDefaults: pauses)
        await c.start()
        await c.setListMode(.messages)
        return c
    }

    private func isInbox(_ item: SidebarItem?) -> Bool {
        if case .systemLabel("INBOX", _)? = item { return true }
        return false
    }

    // MARK: what a banner names

    func testAClickNamesItsMessageThenItsAccountThenJustTheApp() {
        let byKey: (String) -> String? = { $0 == "k1" ? "second" : nil }
        func click(_ info: [AnyHashable: Any]) -> BannerClick { NewMailNotification.click(from: info, accountForPushKey: byKey) }
        let ref = MessageRef(accountId: "second", id: "m")
        XCTAssertEqual(click(NewMailNotification.userInfo(for: ref)), .message(ref), "the app's own banner")
        XCTAssertEqual(click(["k": "k1", "h": "9", "messageID": "m", "accountID": "second"]), .message(ref))
        XCTAssertEqual(click(["k": "k1", "h": "9", "accountID": "second"]), .inbox(accountId: "second"))
        XCTAssertEqual(click(["k": "k1", "h": "9"]), .inbox(accountId: "second"), "the New mail placeholder")
        XCTAssertEqual(click(["k": "gone", "h": "9"]), .app)
        XCTAssertEqual(click(["k": 7, "accountID": 8, "messageID": ["m"]]), .app, "data of the wrong type")
        XCTAssertEqual(click(["messageID": "m"]), .app, "a message with no account names nothing")
        XCTAssertEqual(click([:]), .app)
    }

    // MARK: what it opens

    func testAMessageTheMacHasNotSyncedYetOpensOnceItArrives() async throws {
        let s = try await store()
        let ref = MessageRef(accountId: b, id: "fresh")
        let c = await coordinator(s, Bringing(s, ref))
        await c.openBanner(.message(ref))
        XCTAssertEqual(c.selectedTarget, .message(account: b, id: "fresh"), "the click opened nothing")
    }

    /// A cold launch: the launch sync is already running, and a second `syncNow` would no-op.
    func testItWaitsForTheSyncAlreadyRunning() async throws {
        let s = try await store()
        let ref = MessageRef(accountId: b, id: "fresh")
        let sync = Bringing(s, ref, gate: .milliseconds(200))
        let c = await coordinator(s, sync)
        let launch = Task { await c.syncNow(reconcilingLabels: false) }
        for _ in 0..<2_000 where await sync.deltas == 0 { try await Task.sleep(for: .milliseconds(1)) }
        await c.openBanner(.message(ref))
        XCTAssertEqual(c.selectedTarget, .message(account: b, id: "fresh"))
        let deltas = await sync.deltas
        XCTAssertEqual(deltas, 1, "it synced again for mail the running sync brought")
        await launch.value
    }

    func testAMessageThatNeverArrivesOpensItsAccountsInbox() async throws {
        let s = try await store()
        let c = await coordinator(s)
        await c.select(item: .systemLabel(id: "TRASH", name: "Trash"))
        await c.openBanner(.message(MessageRef(accountId: b, id: "deleted")))
        XCTAssertTrue(isInbox(c.selection), "\(String(describing: c.selection))")
        XCTAssertEqual(c.scopedAccounts, [b])
        XCTAssertNil(c.selectedTarget)
    }

    func testABannerForSeveralOpensItsAccountsInbox() async throws {
        let c = await coordinator(try await store())
        await c.select(item: .allMail)
        await c.openBanner(.inbox(accountId: b))
        XCTAssertTrue(isInbox(c.selection))
        XCTAssertEqual(c.scopedAccounts, [b])
    }

    /// With one account, All Accounts IS that account: the choice saved for a later second account stays All.
    func testWithOneAccountTheScopeIsLeftAlone() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@x.com", sortIndex: 0))
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        let c = await coordinator(s)
        await c.openBanner(.inbox(accountId: a))
        XCTAssertEqual(c.scope, .all)
    }

    func testAnAccountRemovedSinceChangesNothing() async throws {
        let c = await coordinator(try await store())
        await c.select(item: .allMail)
        await c.openBanner(.message(MessageRef(accountId: "gone", id: "old")))
        await c.openBanner(.inbox(accountId: "gone"))
        await c.openBanner(.app)
        XCTAssertEqual(c.selection, .allMail)
        XCTAssertEqual(c.scope, .all)
        XCTAssertNil(c.selectedTarget)
    }

    func testAPausedAccountsInboxAsksFirst() async throws {
        let pauses = FocusPauseDefaults.transient()
        pauses.save(pauses.load().starting(paused: [b]))
        let c = await coordinator(try await store(), pauses: pauses)
        await c.select(item: .allMail)
        await c.openBanner(.inbox(accountId: b))
        XCTAssertEqual(c.pausedAccountPending?.accountId, b)
        XCTAssertEqual(c.selection, .allMail, "it moved before asking")
    }

    /// The wait can be long on a slow network; someone who has started reading is not pulled away.
    func testSomeoneWhoMovedOnDuringTheWaitIsLeftAlone() async throws {
        let s = try await store()
        let ref = MessageRef(accountId: b, id: "fresh")
        let sync = Bringing(s, ref, gate: .milliseconds(300))
        let c = await coordinator(s, sync)
        let opening = Task { await c.openBanner(.message(ref)) }
        for _ in 0..<2_000 where await sync.deltas == 0 { try await Task.sleep(for: .milliseconds(1)) }
        await c.select(.message(account: a, id: "old"))
        await opening.value
        XCTAssertEqual(c.selectedTarget, .message(account: a, id: "old"))
    }

    // MARK: holding a click

    func testAClickThatLaunchesTheAppIsHeldUntilTheMailboxIsReady() async throws {
        let c = await coordinator(try await store())
        var ready = false
        let clicks = BannerClicks(ready: { ready ? c : nil }, openMailbox: {})
        clicks.receive(.message(MessageRef(accountId: b, id: "old")))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(c.selectedTarget)
        ready = true
        clicks.flush()
        await clicks.opening?.value
        XCTAssertEqual(c.selectedTarget, .message(account: b, id: "old"))
        // Once: the next session to become ready must not reopen it.
        await c.select(.message(account: a, id: "old"))
        clicks.flush()
        await clicks.opening?.value
        XCTAssertEqual(c.selectedTarget, .message(account: a, id: "old"))
    }

    func testWithNoWindowTheClickOpensOneEvenWhenItNamesNoMail() async throws {
        let c = await coordinator(try await store())
        var up = false, asked = 0
        let clicks = BannerClicks(ready: { up ? c : nil }, openMailbox: { asked += 1; up = true })
        clicks.receive(.message(MessageRef(accountId: b, id: "old")))
        for _ in 0..<2000 where c.selectedTarget == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(c.selectedTarget, .message(account: b, id: "old"))
        XCTAssertEqual(asked, 1)
        clicks.receive(.app)
        XCTAssertEqual(asked, 1, "a window is up: no second one")
        up = false
        clicks.receive(.app)
        for _ in 0..<2000 where asked < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(asked, 2)
    }
}

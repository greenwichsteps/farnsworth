import XCTest
@testable import FarnsworthUI
import MailStore

/// Notifications per account (founder, 2026-09-29): Inbox, All Mail or None. Every coordinator test
/// has two accounts set DIFFERENTLY, each with an arrival, so a setting applied to the wrong account
/// (or to both) shows up as a banner that should not be there, or one that is missing.
@MainActor
final class NotificationSettingTests: XCTestCase {
    private typealias N = NewMailNotificationTests
    private let a = Account.migratedID
    private let b = "second"
    private let launch = Date(timeIntervalSince1970: 1_000)

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@x.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@x.com", sortIndex: 1))
        for account in [a, b] {
            try await s.upsertLabels(["INBOX", "UNREAD", "TRASH", "SPAM", "Label_1"].map {
                Label(id: $0, name: $0, type: $0 == "Label_1" ? "user" : "system", accountId: account)
            })
        }
        return s
    }

    /// An unread arrival after launch, in the Inbox or (for `filtered`) only under a user label.
    private func arrive(_ s: MailStore, _ id: String, account: String, filtered: Bool = false) async throws {
        try await s.upsertThreads([Thread(id: "t-\(id)", accountId: account)])
        try await s.upsertMessages([Message(id: id, threadId: "t-\(id)", sender: "Ada <ada@x.com>", subject: id,
                                            internalDate: Date(timeIntervalSince1970: 2_000), accountId: account)])
        try await s.upsertMessageLabels([filtered ? "Label_1" : "INBOX", "UNREAD"].map {
            MessageLabel(messageId: id, labelId: $0, accountId: account)
        })
    }

    private func coordinator(_ s: MailStore, _ spy: N.Spy, _ settings: [String: NotificationSetting]) async -> MailboxCoordinator {
        let defaults = NotificationDefaults.transient()
        for (account, setting) in settings { defaults.set(setting, for: account) }
        let c = MailboxCoordinator(store: s, flush: N.FakeFlush(), sync: N.TestSync(), notifications: spy,
                                   scopeDefaults: .transient(), notificationDefaults: defaults,
                                   now: { [launch] in launch })
        await c.start()
        return c
    }

    /// Waits for `expected` to be posted, then gives any stray banner the same time to show up.
    private func posted(_ spy: N.Spy, containing expected: String) async -> [String] {
        for _ in 0..<2000 {
            if await spy.posted().contains(where: { $0.messageID == expected }) { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? await Task.sleep(for: .milliseconds(50))
        return await spy.posted().map(\.messageID)
    }

    func testAnAccountSetToNoneStaysQuietWhileTheOtherStillNotifies() async throws {
        let s = try await store()
        let spy = N.Spy()
        let c = await coordinator(s, spy, [b: .none])
        try await arrive(s, "for-a", account: a)
        try await arrive(s, "for-b", account: b)

        await c.syncNow(reconcilingLabels: false)

        let got = await posted(spy, containing: "for-a")
        XCTAssertEqual(got, ["for-a"])
    }

    func testAllMailNotifiesAboutFilteredMailAndInboxDoesNot() async throws {
        let s = try await store()
        let spy = N.Spy()
        let c = await coordinator(s, spy, [a: .inbox, b: .allMail])
        try await arrive(s, "filtered-a", account: a, filtered: true)
        try await arrive(s, "filtered-b", account: b, filtered: true)

        await c.syncNow(reconcilingLabels: false)

        let got = await posted(spy, containing: "filtered-b")
        XCTAssertEqual(got, ["filtered-b"])
    }

    /// Looking at one account must not silence the other: sync keeps downloading its mail, and the
    /// per-account setting, not the sidebar, is what decides whether it notifies.
    func testAnAccountTheSidebarIsNotShowingStillNotifies() async throws {
        let s = try await store()
        let spy = N.Spy()
        let c = await coordinator(s, spy, [:])
        await c.setScope(.account(a))
        try await arrive(s, "for-b", account: b)

        await c.syncNow(reconcilingLabels: false)

        let got = await posted(spy, containing: "for-b")
        XCTAssertEqual(got, ["for-b"])
    }

    /// And tapping it widens the sidebar so the row is there to select, keeping the account the user
    /// was looking at listed as well.
    func testTappingAnotherAccountsBannerWidensTheScopeToFindIt() async throws {
        let s = try await store()
        let c = await coordinator(s, N.Spy(), [:])
        await c.setScope(.account(a))
        try await arrive(s, "for-b", account: b)
        await c.syncNow(reconcilingLabels: false)

        await c.openFromNotification(messageID: "for-b", accountId: b)

        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(c.selectedTarget?.accountId, b, "the tap selected nothing")
    }

    /// Switching an account's setting mid-session announces mail from then on, not the backlog that
    /// arrived while it was quieter (review, 2026-09-30).
    func testChangingASettingDoesNotReleaseTheBacklog() async throws {
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_000) }
        let clock = Clock()
        let s = try await store()
        let defaults = NotificationDefaults.transient()
        defaults.set(.none, for: b)
        let spy = N.Spy()
        let c = MailboxCoordinator(store: s, flush: N.FakeFlush(), sync: N.TestSync(), notifications: spy,
                                   scopeDefaults: .transient(), notificationDefaults: defaults,
                                   now: { clock.now })
        await c.start()
        try await arrive(s, "backlog", account: b)            // 2_000, while B was set to None
        await c.syncNow(reconcilingLabels: false)

        clock.now = Date(timeIntervalSince1970: 3_000)
        defaults.set(.inbox, for: b)
        await c.syncNow(reconcilingLabels: false)
        try await s.upsertThreads([Thread(id: "t-fresh", accountId: b)])
        try await s.upsertMessages([Message(id: "fresh", threadId: "t-fresh", sender: "Ada <ada@x.com>",
                                            subject: "fresh", internalDate: Date(timeIntervalSince1970: 4_000),
                                            accountId: b)])
        try await s.upsertMessageLabels(["INBOX", "UNREAD"].map {
            MessageLabel(messageId: "fresh", labelId: $0, accountId: b)
        })
        await c.syncNow(reconcilingLabels: false)

        let got = await posted(spy, containing: "fresh")
        XCTAssertEqual(got, ["fresh"], "the backlog from before the change was announced")
    }

    func testTheSummaryDoesNotClaimTheInboxForAllMailArrivals() {
        let many = (0..<6).map {
            MessageSummary(accountId: "a", id: "m\($0)", threadId: "t", subject: nil, sender: nil, snippet: nil,
                           date: nil, labelIds: [], hasAttachments: false)
        }
        XCTAssertEqual(NewMailAlerts.build(many).first?.body, "in your Inbox")
        XCTAssertEqual(NewMailAlerts.build(many, allInInbox: false).first?.body, "in your mail")
    }

    /// Through the coordinator: a burst from an All Mail account is summarised without claiming it
    /// is all in the Inbox.
    func testABurstFromAnAllMailAccountDoesNotSayInbox() async throws {
        let s = try await store()
        let spy = N.Spy()
        let c = await coordinator(s, spy, [b: .allMail])
        for i in 0..<6 { try await arrive(s, "f\(i)", account: b, filtered: true) }

        await c.syncNow(reconcilingLabels: false)

        for _ in 0..<2000 where await spy.posted().isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        let bodies = await spy.posted().map(\.body)
        XCTAssertEqual(bodies, ["in your mail"])
    }

    func testAnAccountNobodyChoseForNotifiesAboutItsInbox() {
        XCTAssertEqual(NotificationDefaults.transient().setting(for: "anyone"), .inbox)
    }

    /// A banner for mail the Inbox does not list opens All Mail, where the row exists; in the Inbox it
    /// would select nothing.
    func testOpeningAFilteredArrivalGoesToAllMail() async throws {
        let s = try await store()
        let c = await coordinator(s, N.Spy(), [b: .allMail])
        try await arrive(s, "filtered-b", account: b, filtered: true)
        try await arrive(s, "inbox-b", account: b)
        await c.syncNow(reconcilingLabels: false)

        await c.openFromNotification(messageID: "filtered-b", accountId: b)
        XCTAssertEqual(c.selection, .allMail)

        await c.openFromNotification(messageID: "inbox-b", accountId: b)
        guard case .systemLabel("INBOX", _)? = c.selection else {
            return XCTFail("an Inbox arrival did not open the Inbox: \(String(describing: c.selection))")
        }
    }

    // MARK: the account sheet

    func testTheSheetShowsTheSavedChoiceAndWritesOnlyAChange() async throws {
        let s = try await store()
        let defaults = NotificationDefaults.transient()
        defaults.set(.allMail, for: b)
        let stored = try await s.account(id: b)
        let account = try XCTUnwrap(stored)

        let untouched = AccountSetupModel(account: account, purpose: .editing, notificationDefaults: defaults)
        XCTAssertEqual(untouched.notifications, .allMail)

        // Confirming a sheet nobody touched records nothing, so a later change to the DEFAULT still
        // reaches an account that never chose.
        final class Writes: @unchecked Sendable { var keys: [String] = [] }
        let writes = Writes()
        let recording = NotificationDefaults(read: { _ in nil }, write: { key, _ in writes.keys.append(key) })
        let fresh = AccountSetupModel(account: account, purpose: .added, notificationDefaults: recording)
        let freshSaved = await fresh.save(to: s)
        XCTAssertTrue(freshSaved)
        XCTAssertEqual(writes.keys, [], "an untouched sheet wrote a notification choice")

        let changed = AccountSetupModel(account: account, purpose: .editing, notificationDefaults: defaults)
        changed.notifications = .none
        let saved = await changed.save(to: s)
        XCTAssertTrue(saved)
        XCTAssertEqual(defaults.setting(for: b), .none)
        XCTAssertEqual(defaults.setting(for: a), .inbox, "the other account's choice moved too")
    }
}

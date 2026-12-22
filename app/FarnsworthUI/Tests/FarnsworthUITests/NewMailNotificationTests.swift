import XCTest
@testable import FarnsworthUI
import MailStore

/// New-message notifications and the dock badge, the while-open half of GRE-385.
///
/// The seam is what makes any of this assertable: `UNUserNotificationCenter` is a singleton that
/// cannot be constructed and refuses to behave outside a bundled signed app. What a notification
/// SAYS and WHEN one is posted are decided here; `LiveNotifications` only delivers.
@MainActor
final class NewMailNotificationTests: XCTestCase {
    actor FakeFlush: MutationFlushing { func flush() async -> FlushOutcome { FlushOutcome() } }
    actor TestSync: MailSyncing {
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
        func delta() async -> [AccountSyncFailure] { [] }
        func reconcileLabels() async -> [AccountSyncFailure] { [] }
    }

    /// Badges are recorded on the MAIN ACTOR, because `setBadge` is a `@MainActor` requirement and no
    /// longer `async` — it only touches `NSApp.dockTile`, and making it a suspension point is what put
    /// an actor hop in the middle of `syncNow`. An actor cannot hold that state, so it lives here; a
    /// `@MainActor final class` is implicitly `Sendable`, which is what lets the actor own one.
    @MainActor final class BadgeLog {
        private(set) var counts: [Int] = []
        func record(_ n: Int) { counts.append(n) }
    }

    /// Note what this spy also pins, without an assertion: `setBadge` is called WITHOUT `await`
    /// throughout this file, and `badgeLog.counts` is read the same way. Making the requirement
    /// `async` again would stop this file compiling, which is the guard — the ordering rule in
    /// `syncNow` is otherwise invisible to a test, since `reloadList` is internal to the coordinator
    /// and the symptom is a SwiftUI layout pass.
    actor Spy: Notifying {
        private(set) var alerts: [NewMailAlert] = []
        nonisolated let badgeLog = BadgeLog()
        func notify(_ alerts: [NewMailAlert]) async { self.alerts.append(contentsOf: alerts) }
        @MainActor func setBadge(_ count: Int) { badgeLog.record(count) }
        func posted() -> [NewMailAlert] { alerts }
    }

    /// Posting is deliberately detached from the sync (see `announceNewMail`), so a test cannot read
    /// the spy the instant `syncNow` returns. Bounded, so a regression fails rather than hangs.
    private func postedAlerts(_ spy: Spy, expecting count: Int) async -> [NewMailAlert] {
        for _ in 0..<2000 {
            let posted = await spy.posted()
            if posted.count >= count { return posted }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await spy.posted()
    }

    private let launch = Date(timeIntervalSince1970: 1_000)

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "UNREAD", "TRASH"].map { Label(id: $0, name: $0, type: "system") })
        return s
    }

    /// Adds an INBOX message, unread unless told otherwise.
    private func arrive(_ s: MailStore, id: String, at seconds: TimeInterval,
                        sender: String = "Ada <ada@x.com>", subject: String = "Hello",
                        snippet: String = "hi there", unread: Bool = true) async throws {
        try await s.upsertThreads([Thread(id: "t-\(id)")])
        try await s.upsertMessages([Message(id: id, threadId: "t-\(id)", sender: sender, subject: subject,
                                            snippet: snippet, internalDate: Date(timeIntervalSince1970: seconds))])
        var labels = [MessageLabel(messageId: id, labelId: "INBOX")]
        if unread { labels.append(MessageLabel(messageId: id, labelId: "UNREAD")) }
        try await s.upsertMessageLabels(labels)
    }

    private func coordinator(_ s: MailStore, _ spy: Spy) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, flush: FakeFlush(), sync: TestSync(), notifications: spy,
                                   now: { [launch] in launch })
        await c.start()
        return c
    }

    /// The decision the whole feature rests on. This account carries 108 unread; a nil or persisted
    /// watermark would greet a first launch with 108 banners.
    func testMailThatWasAlreadyWaitingIsNotAnnounced() async throws {
        let s = try await store()
        try await arrive(s, id: "old", at: 500)     // before launch
        let spy = Spy()
        let c = await coordinator(s, spy)

        await c.syncNow(reconcilingLabels: false)

        let posted = await spy.posted()
        XCTAssertTrue(posted.isEmpty, "mail that was already unread at launch announced itself")
    }

    func testMailArrivingWhileRunningIsAnnounced() async throws {
        let s = try await store()
        let spy = Spy()
        let c = await coordinator(s, spy)
        try await arrive(s, id: "new", at: 2_000)   // after launch

        await c.syncNow(reconcilingLabels: false)

        let posted = await postedAlerts(spy, expecting: 1)
        XCTAssertEqual(posted.map(\.messageID), ["new"])
        XCTAssertEqual(posted.first?.title, "Ada")
        XCTAssertTrue(posted.first?.body.contains("Hello") == true)
    }

    /// The watermark has to move, or every later sync re-announces the same message.
    func testTheSameMessageIsNotAnnouncedTwice() async throws {
        let s = try await store()
        let spy = Spy()
        let c = await coordinator(s, spy)
        try await arrive(s, id: "new", at: 2_000)

        await c.syncNow(reconcilingLabels: false)
        _ = await postedAlerts(spy, expecting: 1)
        await c.syncNow(reconcilingLabels: false)

        let posted = await spy.posted()
        XCTAssertEqual(posted.count, 1, "the same message announced itself on every sync")
    }

    /// Read in Gmail web on the phone, so there is nothing to tell the Mac about.
    func testMailAlreadyReadElsewhereIsNotAnnounced() async throws {
        let s = try await store()
        let spy = Spy()
        let c = await coordinator(s, spy)
        try await arrive(s, id: "seen", at: 2_000, unread: false)

        await c.syncNow(reconcilingLabels: false)

        let posted = await spy.posted()
        XCTAssertTrue(posted.isEmpty)
    }

    /// The badge follows the unread count, NOT the sync. Opening a message marks it read, which is
    /// not a sync, so a badge tied to syncs reported the wrong number until the next poll: the
    /// founder saw it fail to clear on clicking a message (2026-09-22).
    func testOpeningAMessageClearsTheBadgeWithoutWaitingForASync() async throws {
        let s = try await store()
        try await arrive(s, id: "a", at: 500)
        let spy = Spy()
        let c = await coordinator(s, spy)
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        let armed = spy.badgeLog.counts.last
        XCTAssertEqual(armed, 1, "nothing to clear, so this proves nothing")

        await c.select(.thread("t-a"))   // mark-read-on-open, no sync involved

        let badges = spy.badgeLog.counts
        XCTAssertEqual(badges.last, 0, "the badge waited for a sync to notice the mail was read")
    }

    /// The badge is set on EVERY sync, including ones with no new mail, because it also has to FALL
    /// when mail is read.
    func testTheBadgeIsSetEvenWhenNothingArrived() async throws {
        let s = try await store()
        let spy = Spy()
        let c = await coordinator(s, spy)

        await c.syncNow(reconcilingLabels: false)

        let badges = spy.badgeLog.counts
        XCTAssertEqual(badges.last, 0)
        XCTAssertFalse(badges.isEmpty, "a sync that brought nothing skipped the badge entirely")
    }

    func testTheBadgeCountsUnreadInboxConversations() async throws {
        let s = try await store()
        try await arrive(s, id: "a", at: 500)
        try await arrive(s, id: "b", at: 600)
        let spy = Spy()
        let c = await coordinator(s, spy)

        await c.syncNow(reconcilingLabels: false)

        let badges = spy.badgeLog.counts
        XCTAssertEqual(badges.last, 2)
    }

    /// GRE-384 final review M1, two accounts. The first account splits Social out of its Inbox; the
    /// second does not. The same new Social message lands in both after launch: only the second
    /// account's is Inbox mail, so only it notifies, the Dock badge counts only it, and tapping it
    /// lands on a row the split Inbox actually lists.
    func testASplitOutTabsNewMailIsNotAnnouncedAsInboxMail() async throws {
        let s = try await CategorizedInboxFixture.store()   // all dated before launch: nothing to announce
        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social])
        for (account, prefix) in [(Account.migratedID, "a"), ("second", "b")] {
            let id = "\(prefix)-new-social"
            try await s.upsertThreads([Thread(id: "t-\(id)", accountId: account)])
            try await s.upsertMessages([Message(id: id, threadId: "t-\(id)", sender: "Ada <ada@x.com>",
                                                subject: "Hi", internalDate: Date(timeIntervalSince1970: 2_000),
                                                accountId: account)])
            try await s.upsertMessageLabels(["INBOX", "UNREAD", "CATEGORY_SOCIAL"].map {
                MessageLabel(messageId: id, labelId: $0, accountId: account)
            })
        }
        let spy = Spy()
        let c = await coordinator(s, spy)
        XCTAssertEqual(c.scopedAccounts, CategorizedInboxFixture.both, "the scope has to span both accounts")

        await c.syncNow(reconcilingLabels: false)

        let posted = await postedAlerts(spy, expecting: 1)
        try? await Task.sleep(for: .milliseconds(50))   // a second, wrong alert would land here
        let all = await spy.posted()
        XCTAssertEqual(posted.map(\.messageID), ["b-new-social"])
        XCTAssertEqual(all.map(\.messageID), ["b-new-social"], "the split-out Social mail notified as Inbox mail")
        // Inbox badge: a-plain, a-promo, b-plain, b-social, b-promo from the fixture, plus b-new-social.
        XCTAssertEqual(spy.badgeLog.counts.last, 6, "the Dock badge disagrees with what notified")

        await c.openFromNotification(messageID: "b-new-social", accountId: "second")
        XCTAssertEqual(c.selectedTarget, .thread(account: "second", id: "t-b-new-social"))
        XCTAssertTrue(c.list.rows.contains { $0.id == .thread(account: "second", id: "t-b-new-social") },
                      "the notification opened a conversation the Inbox does not list")
    }
}

/// What a notification says, with no store and no notification centre in sight.
final class NewMailAlertTextTests: XCTestCase {
    private func summary(id: String = "m1", sender: String? = "Ada Lovelace <ada@x.com>",
                         subject: String? = "Re: the engine", snippet: String? = "as discussed") -> MessageSummary {
        MessageSummary(accountId: Account.migratedID, id: id, threadId: "t1", subject: subject, sender: sender, snippet: snippet,
                       date: Date(timeIntervalSince1970: 1), labelIds: ["INBOX"], hasAttachments: false)
    }

    func testItReadsAsSenderThenSubjectThenSnippet() {
        let alerts = NewMailAlerts.build([summary()])
        XCTAssertEqual(alerts.first?.title, "Ada Lovelace")
        XCTAssertEqual(alerts.first?.body, "Re: the engine\nas discussed")
    }

    /// A message with neither still has to say something, or the banner is a blank rectangle.
    func testAMessageWithNoSubjectAndNoSnippetStillSaysSomething() {
        let alerts = NewMailAlerts.build([summary(subject: nil, snippet: nil)])
        XCTAssertEqual(alerts.first?.body, "(no subject)")
    }

    func testAMessageWithNoSenderAtAllIsNamed() {
        let alerts = NewMailAlerts.build([summary(sender: nil)])
        XCTAssertEqual(alerts.first?.title, "Unknown sender")
    }

    /// Gmail's snippet is HTML-escaped (GRE-447 lesson 5), and a notification is the one surface
    /// with no web view to hide it.
    func testTheSnippetIsDecodedNotShownRaw() {
        let alerts = NewMailAlerts.build([summary(subject: nil, snippet: "Let&#39;s go")])
        XCTAssertEqual(alerts.first?.body, "Let's go")
    }

    /// A burst collapses. Returning from a long offline stretch should not be a hundred banners.
    func testALargeBurstCollapsesIntoOne() {
        let many = (0..<12).map { summary(id: "m\($0)") }
        let alerts = NewMailAlerts.build(many)
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.title, "12 new messages")
        XCTAssertEqual(alerts.first?.messageID, "m0", "the summary must still open something")
    }

    func testNothingInNothingOut() {
        XCTAssertTrue(NewMailAlerts.build([]).isEmpty)
    }
}

import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI
import MailStore

/// A macOS Focus pauses accounts (GRE-635): the coordinator leaves them out of All Accounts, asks
/// before showing one, and puts the person's own scope back when the Focus ends. Two accounts with
/// DIFFERENT amounts of unread Inbox mail (one for `a`, two for `p`), so a pause applied to the wrong
/// account, or to neither, shows up as the wrong rows or the wrong count.
@MainActor
final class FocusPauseCoordinatorTests: XCTestCase {
    private typealias N = NewMailNotificationTests
    private let a = Account.migratedID
    private let p = "paused"

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@x.com", sortIndex: 0, setupCompletedAt: .distantPast))
        try await s.upsertAccount(Account(id: p, email: "p@x.com", sortIndex: 1, setupCompletedAt: .distantPast))
        for account in [a, p] {
            try await s.upsertLabels(["INBOX", "UNREAD", "TRASH", "SPAM"].map {
                Label(id: $0, name: $0, type: "system", accountId: account)
            })
        }
        for (id, account) in [("a-1", a), ("p-1", p), ("p-2", p)] {
            try await s.upsertThreads([Thread(id: "t-\(id)", accountId: account)])
            try await s.upsertMessages([Message(id: id, threadId: "t-\(id)", sender: "Ada <ada@x.com>", subject: id,
                                                internalDate: Date(timeIntervalSince1970: 500), accountId: account)])
            try await s.upsertMessageLabels(["INBOX", "UNREAD"].map {
                MessageLabel(messageId: id, labelId: $0, accountId: account)
            })
        }
        return s
    }

    private struct Fixture {
        let store: MailStore
        let scopes: ScopeDefaults
        let pauses: FocusPauseDefaults
        let spy: N.Spy
    }

    private func fixture() async throws -> Fixture {
        Fixture(store: try await store(), scopes: .transient(), pauses: .transient(), spy: N.Spy())
    }

    private func coordinator(_ f: Fixture) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: f.store, flush: N.FakeFlush(), sync: N.TestSync(), notifications: f.spy,
                                   scopeDefaults: f.scopes, notificationDefaults: .transient(),
                                   focusPauseDefaults: f.pauses,
                                   now: { Date(timeIntervalSince1970: 1_000) })
        await c.start()
        return c
    }

    /// What the Focus filter does: write the new Focus's list, then tell the coordinator.
    private func focus(_ paused: Set<String>, _ f: Fixture, _ c: MailboxCoordinator) async {
        f.pauses.save(f.pauses.load().starting(paused: paused))
        await c.focusChanged()
    }

    private func listedAccounts(_ c: MailboxCoordinator) -> Set<String> { Set(c.list.rows.map(\.id.accountId)) }

    /// A Focus the filter writes after `start` read the defaults but before the session is `.ready`
    /// (so the filter could not call `focusChanged`) still applies (GRE-635 fix round 1). The write
    /// lands in `listReady`, the moment the session becomes `.ready`, inside `start`.
    func testAFocusWrittenWhileStartIsRunningApplies() async throws {
        let f = try await fixture()
        let c = MailboxCoordinator(store: f.store, flush: N.FakeFlush(), sync: N.TestSync(), notifications: f.spy,
                                   scopeDefaults: f.scopes, notificationDefaults: .transient(),
                                   focusPauseDefaults: f.pauses,
                                   now: { Date(timeIntervalSince1970: 1_000) })
        await c.start(listReady: { f.pauses.save(f.pauses.load().starting(paused: [self.p])) })

        XCTAssertEqual(c.focusPause.paused, [p])
        XCTAssertEqual(c.scopedAccounts, [a])
        XCTAssertEqual(listedAccounts(c), [a])
    }

    func testAllAccountsLeavesOutAPausedAccount() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        XCTAssertEqual(c.sidebar.unread["INBOX"], 3, "the fixture counts both accounts before any Focus")

        await focus([p], f, c)

        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(c.scopedAccounts, [a])
        XCTAssertEqual(listedAccounts(c), [a])
        XCTAssertEqual(c.sidebar.unread["INBOX"], 1)
        XCTAssertEqual(f.spy.badgeLog.counts.last, 1)
    }

    func testChoosingAPausedAccountAsksFirst() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        XCTAssertFalse(c.isModalPresented, "something else holds the keyboard, so this test would see nothing")

        await c.setScope(.account(p))

        XCTAssertEqual(c.pausedAccountPending, PausedAccountRequest(accountId: p, title: "p@x.com", open: nil))
        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(c.scopedAccounts, [a])
        XCTAssertTrue(c.isModalPresented)
        XCTAssertEqual(f.scopes.load(), .all, "asking saved the choice before the person answered")
    }

    func testShowAfterAskingOpensItAndSavesTheChoice() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setScope(.account(p))

        await c.confirmPausedAccount(try XCTUnwrap(c.pausedAccountPending))

        XCTAssertNil(c.pausedAccountPending)
        XCTAssertFalse(c.isModalPresented)
        XCTAssertEqual(c.scope, .account(p))
        XCTAssertEqual(c.scopedAccounts, [p])
        XCTAssertEqual(listedAccounts(c), [p])
        XCTAssertEqual(c.sidebar.unread["INBOX"], 2)
        XCTAssertEqual(f.scopes.load(), .account(p))
        XCTAssertEqual(c.focusPause.overridden, [p])
        XCTAssertEqual(f.pauses.load().overridden, [p])

        // Going back to All Accounts does not bring the overridden account into it.
        await c.setScope(.all)
        XCTAssertEqual(c.scopedAccounts, [a])
        // And choosing it again does not ask again.
        await c.setScope(.account(p))
        XCTAssertNil(c.pausedAccountPending)
        XCTAssertEqual(c.scope, .account(p))
    }

    func testCancelLeavesTheScope() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setScope(.account(p))

        c.cancelPausedAccount()

        XCTAssertNil(c.pausedAccountPending)
        XCTAssertFalse(c.isModalPresented)
        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(c.scopedAccounts, [a])
        XCTAssertEqual(f.scopes.load(), .all)
        XCTAssertEqual(c.focusPause.overridden, [])
        XCTAssertEqual(f.pauses.load().overridden, [])
    }

    func testAFocusOnTheScopedAccountShowsAllWithoutSavingIt() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await c.setScope(.account(p))

        await focus([p], f, c)

        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(c.scopedAccounts, [a])
        XCTAssertEqual(listedAccounts(c), [a])
        XCTAssertEqual(f.scopes.load(), .account(p), "the Focus saved its move over the person's choice")
    }

    func testWhenTheFocusEndsTheChosenScopeComesBack() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await c.setScope(.account(p))
        await focus([p], f, c)
        XCTAssertEqual(c.scope, .all)

        await focus([], f, c)

        XCTAssertEqual(c.scope, .account(p))
        XCTAssertEqual(c.scopedAccounts, [p])
        XCTAssertEqual(listedAccounts(c), [p])
        XCTAssertEqual(c.sidebar.unread["INBOX"], 2)

        // The same across a relaunch made during the Focus: what comes back is the stored choice.
        let g = try await fixture()
        let first = await coordinator(Fixture(store: g.store, scopes: g.scopes, pauses: g.pauses, spy: N.Spy()))
        await first.setScope(.account(p))
        await focus([p], g, first)
        let relaunched = await coordinator(Fixture(store: g.store, scopes: g.scopes, pauses: g.pauses, spy: N.Spy()))
        XCTAssertEqual(relaunched.scope, .all)
        await focus([], g, relaunched)
        XCTAssertEqual(relaunched.scope, .account(p), "the Focus's All Accounts replaced the person's scope")
    }

    func testARelaunchDuringAFocusKeepsThePauseAndTheOverride() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setScope(.account(p))
        await c.confirmPausedAccount(try XCTUnwrap(c.pausedAccountPending))

        let relaunched = await coordinator(Fixture(store: f.store, scopes: f.scopes, pauses: f.pauses, spy: N.Spy()))

        XCTAssertEqual(relaunched.focusPause, FocusPause(paused: [p], overridden: [p]))
        XCTAssertEqual(relaunched.scope, .account(p))
        XCTAssertEqual(relaunched.scopedAccounts, [p])
        XCTAssertNil(relaunched.pausedAccountPending)
        await relaunched.setScope(.all)
        XCTAssertEqual(relaunched.scopedAccounts, [a])
    }

    /// The dialog may clear the question on dismissal before Show's action runs, so the request is
    /// carried whole and confirming it still works with nothing pending.
    func testShowWorksAfterTheDialogClearedTheQuestion() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setScope(.account(p))
        let request = try XCTUnwrap(c.pausedAccountPending)
        c.cancelPausedAccount()

        await c.confirmPausedAccount(request)

        XCTAssertNil(c.pausedAccountPending)
        XCTAssertEqual(c.scope, .account(p))
        XCTAssertEqual(c.scopedAccounts, [p])
        XCTAssertEqual(c.focusPause.overridden, [p])
        XCTAssertEqual(f.scopes.load(), .account(p))
    }

    /// A Focus that ended while the alert was up: Show must not leave an override behind for the next one.
    func testShowAfterTheFocusChangedAddsNoOverride() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setScope(.account(p))
        let request = try XCTUnwrap(c.pausedAccountPending)
        await focus([], f, c)

        await c.confirmPausedAccount(request)

        XCTAssertEqual(c.focusPause.overridden, [])
        XCTAssertEqual(f.pauses.load().overridden, [])
        XCTAssertNil(c.pausedAccountPending)
        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(f.scopes.load(), .all)
    }

    /// Review Focus 1: the question is about a pause that may end while it is up.
    func testAFocusChangeWhileAskingClosesTheQuestion() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setScope(.account(p))

        await focus([p], f, c)
        XCTAssertNotNil(c.pausedAccountPending, "a Focus that still pauses the account closed the question")

        await focus([], f, c)

        XCTAssertNil(c.pausedAccountPending)
        XCTAssertFalse(c.isModalPresented)
        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(c.scopedAccounts, [a, p])
    }

    /// Review Focus 3: during a Focus the shown scope is already All, so the fallback must still be saved.
    func testARemovedAccountStillFallsBackToAllAndSavesIt() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await c.setScope(.account(p))
        await focus([p], f, c)

        try await f.store.removeAccount(id: p)
        await c.reloadAccounts()

        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(f.scopes.load(), .all, "a removed account's scope stayed saved")
        await focus([], f, c)
        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(c.scopedAccounts, [a])
    }

    /// A banner posted before the Focus began, or a Spotlight result: both come through here.
    func testOpeningAPausedAccountsMessageAsksFirstThenOpensIt() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setListMode(.messages)

        await c.openFromNotification(messageID: "p-2", accountId: p)

        XCTAssertEqual(c.pausedAccountPending,
                       PausedAccountRequest(accountId: p, title: "p@x.com", open: MessageRef(accountId: p, id: "p-2")))
        XCTAssertEqual(c.scope, .all)
        XCTAssertNotEqual(c.selectedTarget?.accountId, p, "it opened before asking")

        await c.confirmPausedAccount(try XCTUnwrap(c.pausedAccountPending))

        XCTAssertNil(c.pausedAccountPending)
        XCTAssertEqual(c.scope, .account(p))
        XCTAssertEqual(c.selectedTarget, .message(account: p, id: "p-2"))
    }

    /// An overridden account is never in All Accounts, so its banner opens it in its own scope.
    func testOpeningAnOverriddenAccountsMessageFromAllAccountsOpensItsOwnScope() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setScope(.account(p))
        await c.confirmPausedAccount(try XCTUnwrap(c.pausedAccountPending))
        await c.setScope(.all)
        XCTAssertEqual(c.scopedAccounts, [a])
        await c.setListMode(.messages)

        await c.openFromNotification(messageID: "p-1", accountId: p)

        XCTAssertNil(c.pausedAccountPending, "an overridden account asked again")
        XCTAssertEqual(c.scope, .account(p))
        XCTAssertEqual(c.selectedTarget, .message(account: p, id: "p-1"))
    }

    func testShowAnywayWhenEveryAccountIsPaused() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        XCTAssertFalse(c.everyAccountPaused)
        await focus([p], f, c)
        XCTAssertFalse(c.everyAccountPaused, "one active account left, so not every account is paused")

        await focus([a, p], f, c)
        XCTAssertTrue(c.everyAccountPaused)
        XCTAssertEqual(c.scopedAccounts, [])
        XCTAssertEqual(listedAccounts(c), [])
        XCTAssertEqual(f.spy.badgeLog.counts.last, 0)

        await c.showPausedAnyway()

        XCTAssertFalse(c.everyAccountPaused, "the empty state stayed up after Show Anyway")
        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(c.scopedAccounts, [a, p])
        XCTAssertEqual(listedAccounts(c), [a, p])
        XCTAssertEqual(c.sidebar.unread["INBOX"], 3)
        XCTAssertTrue(f.pauses.load().showingAnyway)
        await c.setScope(.account(p))
        XCTAssertNil(c.pausedAccountPending, "Show Anyway still asked about each account")
        XCTAssertEqual(c.scope, .account(p))
    }

    /// Final review 1: every account paused, then Show on ONE of them from the scope popup. That
    /// account's mail is what is shown, so the list must not still say every account is paused.
    func testShowingOneAccountWhenEveryAccountIsPausedListsIt() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([a, p], f, c)
        XCTAssertTrue(c.everyAccountPaused)

        await c.setScope(.account(p))
        await c.confirmPausedAccount(try XCTUnwrap(c.pausedAccountPending))

        XCTAssertFalse(c.everyAccountPaused, "the list still says every account is paused over the shown account")
        XCTAssertEqual(c.scope, .account(p))
        XCTAssertEqual(c.scopedAccounts, [p])
        XCTAssertEqual(listedAccounts(c), [p])

        // Back to All Accounts: the overridden account is not in it, so nothing shows and the list says why.
        await c.setScope(.all)
        XCTAssertTrue(c.everyAccountPaused)
        XCTAssertEqual(c.scopedAccounts, [])
    }

    /// Final review 1, the banner route: one account's message opened while every account is paused.
    func testOpeningAMessageWhenEveryAccountIsPausedListsItsAccount() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([a, p], f, c)
        await c.setListMode(.messages)

        await c.openFromNotification(messageID: "a-1", accountId: a)
        await c.confirmPausedAccount(try XCTUnwrap(c.pausedAccountPending))

        XCTAssertFalse(c.everyAccountPaused, "the list still says every account is paused over the opened message")
        XCTAssertEqual(c.scope, .account(a))
        XCTAssertEqual(listedAccounts(c), [a])
        XCTAssertEqual(c.selectedTarget, .message(account: a, id: "a-1"))
    }

    /// Final review 3: the Focus ended while "Show it anyway?" was up for a banner. Show adds no
    /// override (nothing is paused now) but still opens the message the question came from.
    func testShowForABannerAfterTheFocusEndedStillOpensTheMessage() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setListMode(.messages)
        await c.openFromNotification(messageID: "p-2", accountId: p)
        let request = try XCTUnwrap(c.pausedAccountPending)
        await focus([], f, c)

        await c.confirmPausedAccount(request)

        XCTAssertNil(c.pausedAccountPending)
        XCTAssertEqual(c.focusPause.overridden, [])
        XCTAssertEqual(f.pauses.load().overridden, [])
        XCTAssertEqual(c.scope, .all, "p is in All Accounts again, so the message opens there")
        XCTAssertEqual(c.selectedTarget, .message(account: p, id: "p-2"), "Show dropped the message")
    }

    // MARK: new-mail banners (GRE-635 Task 4)

    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_000) }

    private func arrive(_ s: MailStore, _ id: String, account: String, at: TimeInterval) async throws {
        try await s.upsertThreads([Thread(id: "t-\(id)", accountId: account)])
        try await s.upsertMessages([Message(id: id, threadId: "t-\(id)", sender: "Ada <ada@x.com>", subject: id,
                                            internalDate: Date(timeIntervalSince1970: at), accountId: account)])
        try await s.upsertMessageLabels(["INBOX", "UNREAD"].map { MessageLabel(messageId: id, labelId: $0, accountId: account) })
    }

    private func clocked(_ f: Fixture, _ clock: Clock) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: f.store, flush: N.FakeFlush(), sync: N.TestSync(), notifications: f.spy,
                                   scopeDefaults: f.scopes, notificationDefaults: .transient(),
                                   focusPauseDefaults: f.pauses, now: { clock.now })
        await c.start()
        return c
    }

    /// Waits for `expected`, then gives any stray banner the same time to show up.
    private func posted(_ spy: N.Spy, containing expected: String) async -> [String] {
        for _ in 0..<2000 {
            if await spy.posted().contains(where: { $0.messageID == expected }) { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        try? await Task.sleep(for: .milliseconds(50))
        return await spy.posted().map(\.messageID)
    }

    func testAPausedAccountPostsNoBanner() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        try await arrive(f.store, "for-p", account: p, at: 2_000)
        try await arrive(f.store, "for-a", account: a, at: 2_000)

        await c.syncNow(reconcilingLabels: false)

        let got = await posted(f.spy, containing: "for-a")
        XCTAssertEqual(got, ["for-a"], "the paused account's mail posted, or the active account's did not")
    }

    func testAnOverriddenAccountStaysSilent() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setScope(.account(p))
        await c.confirmPausedAccount(try XCTUnwrap(c.pausedAccountPending))
        try await arrive(f.store, "for-p", account: p, at: 2_000)
        try await arrive(f.store, "for-a", account: a, at: 2_000)

        await c.syncNow(reconcilingLabels: false)

        let got = await posted(f.spy, containing: "for-a")
        XCTAssertEqual(got, ["for-a"], "looking at a paused account made it announce")
    }

    /// Review Focus 5: mail that came while it was paused is not announced when the Focus ends.
    func testMailFromWhileItWasPausedIsNotAnnouncedAfter() async throws {
        let clock = Clock()
        let f = try await fixture()
        let c = await clocked(f, clock)
        await focus([p], f, c)
        await c.syncNow(reconcilingLabels: false)
        try await arrive(f.store, "while-paused", account: p, at: 2_000)
        clock.now = Date(timeIntervalSince1970: 3_000)
        await c.syncNow(reconcilingLabels: false)

        clock.now = Date(timeIntervalSince1970: 3_500)
        await focus([], f, c)
        await c.syncNow(reconcilingLabels: false)
        try await arrive(f.store, "after", account: p, at: 4_000)
        await c.syncNow(reconcilingLabels: false)

        let got = await posted(f.spy, containing: "after")
        XCTAssertEqual(got, ["after"], "the mail from while it was paused was announced")
    }

    /// Final review 2: the floor is the moment the Focus ended, not the next sync tick after it, so
    /// mail that came between the two is announced; mail from while it was paused still is not.
    func testMailBetweenTheFocusEndingAndTheNextTickIsAnnounced() async throws {
        let clock = Clock()
        let f = try await fixture()
        let c = await clocked(f, clock)
        await focus([p], f, c)
        await c.syncNow(reconcilingLabels: false)
        try await arrive(f.store, "while-paused", account: p, at: 2_000)
        clock.now = Date(timeIntervalSince1970: 3_000)
        await c.syncNow(reconcilingLabels: false)

        clock.now = Date(timeIntervalSince1970: 3_500)
        await focus([], f, c)
        try await arrive(f.store, "between", account: p, at: 3_700)
        clock.now = Date(timeIntervalSince1970: 4_000)
        await c.syncNow(reconcilingLabels: false)

        let got = await posted(f.spy, containing: "between")
        XCTAssertEqual(got, ["between"], "mail between the Focus ending and the next tick was dropped, or the paused mail posted")
    }

    // MARK: the empty state (GRE-635 Task 5)

    /// Every account paused: the real `MailListView` says why IN PLACE of the list, with Show Anyway.
    ///
    /// A headless hosting view exposes no accessibility tree (tried: the host reports no children), so
    /// the copy is checked by picture: the list's rendering must be pixel-identical to an
    /// `EmptyStateView` built from the binding copy as literals, so a changed word, a different button
    /// title, or a list drawn underneath all fail. The button must also fit the narrowest list column.
    /// With `FW_RENDER_DIR` set it writes the picture. Show Anyway itself is pinned through the
    /// coordinator (`testShowAnywayWhenEveryAccountIsPaused`); here the list comes back after it.
    func testEveryAccountPausedShowsWhyAndShowAnyway() async throws {
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([a, p], f, c)
        XCTAssertTrue(c.everyAccountPaused)

        let size = NSSize(width: MailboxColumns.listMin, height: 400)
        let window = hostInWindow(ListHost(coordinator: c), size: size)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        XCTAssertNil(Self.firstTableView(in: host), "the list was drawn under the empty state")

        let expected = hostInWindow(EmptyStateView(message: "Your accounts are paused by your current Focus.",
                                                   systemImage: "moon", actionTitle: "Show Anyway") {}
                                        .environment(\.palette, .light), size: size)
        defer { expected.close() }
        let drawn = try bitmap(host)
        XCTAssertEqual(drawn.tiffRepresentation, try bitmap(try XCTUnwrap(expected.contentView)).tiffRepresentation,
                       "the empty state does not read \"Your accounts are paused by your current Focus.\" [Show Anyway]")
        if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
            try XCTUnwrap(drawn.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("focus-every-account-paused.png"))
        }

        let button = NSHostingView(rootView: Button("Show Anyway") {}.buttonStyle(PrimaryButtonStyle())
            .environment(\.palette, .light)).fittingSize.width
        XCTAssertLessThanOrEqual(button, MailboxColumns.listMin - 2 * Space.s6, "Show Anyway overflows the narrowest list")

        await c.showPausedAnyway()
        host.layoutSubtreeIfNeeded()
        for _ in 0..<50 where Self.firstTableView(in: host) == nil {
            try await Task.sleep(for: .milliseconds(20)); host.layoutSubtreeIfNeeded()
        }
        XCTAssertNotNil(Self.firstTableView(in: host), "the list did not come back after Show Anyway")
    }

    /// The menu note and the alert cannot be rendered headlessly (live checks), so their words are
    /// pinned here, verbatim from the design, with the alert titled by `Account.title` as the popup is.
    func testTheMenuNoteAndTheAlertSayTheDesignsWords() async throws {
        XCTAssertEqual(ScopePicker.pausedNote, "Paused by Focus")
        XCTAssertEqual(FocusPausedCopy.alertMessage, "Its notifications stay off until the Focus ends.")
        XCTAssertEqual(FocusPausedCopy.alertConfirm, "Show")
        let f = try await fixture()
        let c = await coordinator(f)
        await focus([p], f, c)
        await c.setScope(.account(p))
        let request = try XCTUnwrap(c.pausedAccountPending)
        XCTAssertEqual(FocusPausedCopy.alertTitle(request.title), "p@x.com is paused by your current Focus. Show it anyway?")
    }

    /// macOS menus draw only an item's first Text, so the note rides in the item's own title.
    func testTheMenuItemTitleCarriesThePausedNote() {
        let known = [Account(id: "w", email: "work@example.com", sortIndex: 0),
                     Account(id: "o", email: "other@example.com", sortIndex: 1)]
        XCTAssertEqual(ScopePicker.menuTitle(for: "w", known: known, pause: FocusPause(paused: ["w"])),
                       "work@example.com (Paused by Focus)")
        XCTAssertEqual(ScopePicker.menuTitle(for: "o", known: known, pause: FocusPause(paused: ["w"])),
                       "other@example.com")
        XCTAssertEqual(ScopePicker.menuTitle(for: "w", known: known, pause: FocusPause(paused: ["w"], overridden: ["w"])),
                       "work@example.com (Paused by Focus)")
    }

    private struct ListHost: View {
        let coordinator: MailboxCoordinator
        @FocusState private var pane: MailboxPane?
        var body: some View {
            MailListView(coordinator: coordinator, focusedPane: $pane).environment(\.palette, .light)
        }
    }

    private func hostInWindow(_ view: some View, size: NSSize) -> NSWindow {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private static func firstTableView(in view: NSView) -> NSTableView? {
        if let t = view as? NSTableView { return t }
        for sub in view.subviews { if let found = firstTableView(in: sub) { return found } }
        return nil
    }
}

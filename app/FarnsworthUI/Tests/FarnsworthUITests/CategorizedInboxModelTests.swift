import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-384: the sidebar and the list follow each account's Categorized Inbox rule.
@MainActor
final class CategorizedInboxModelTests: XCTestCase {
    private let both = CategorizedInboxFixture.both
    private let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")

    private func categoryRows(_ m: SidebarModel) -> [SidebarItem]? {
        m.sections.first { $0.id == "categories" }?.items
    }

    /// Founder decision: with no account categorized, the always-on category rows go away.
    func testWithNoCategorizedAccountThereAreNoCategoryRows() async throws {
        let s = try await CategorizedInboxFixture.store()
        let m = SidebarModel(store: s)
        await m.load(accounts: both)
        XCTAssertNil(categoryRows(m))
    }

    func testCategoryRowsAreTheUnionOfTheScopedAccountsTabs() async throws {
        let s = try await CategorizedInboxFixture.store()
        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social])
        try await CategorizedInboxFixture.categorize(s, "second", [.promotions, .forums])
        let m = SidebarModel(store: s)
        await m.load(accounts: both)
        XCTAssertEqual(categoryRows(m), [.category(.social), .category(.promotions), .category(.forums)])
        await m.load(accounts: [Account.migratedID])
        XCTAssertEqual(categoryRows(m), [.category(.social)])
        await m.load(accounts: ["second"])
        XCTAssertEqual(categoryRows(m), [.category(.promotions), .category(.forums)])
    }

    /// The Inbox badge (and so the Dock badge, which reads it) counts what the Inbox shows.
    func testTheInboxBadgeCountsWhatTheSplitInboxShows() async throws {
        let s = try await CategorizedInboxFixture.store()
        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social, .promotions])
        let m = SidebarModel(store: s)
        await m.load(accounts: both)
        XCTAssertEqual(m.unread["INBOX"], 4)
        m.mode = .messages
        await m.load(accounts: both)
        XCTAssertEqual(m.unread["INBOX"], 4)
        await m.load(accounts: [Account.migratedID])
        XCTAssertEqual(m.unread["INBOX"], 1)
    }

    /// Parity pin, not a proof the override never runs: this fixture has nothing split, so the plain
    /// label count and the split-aware count agree by construction and this test passes whether or not
    /// the `isSplit(in:)` guard in `SidebarModel.load` exists at all (Controller ruling, Task 3 brief
    /// NOTE 4). `testTheInboxBadgeCountsWhatTheSplitInboxShows` above is what actually exercises the
    /// guard; Step 8's mutation checks are what prove it is load-bearing.
    func testTheInboxBadgeIsTheLabelCountWhenNothingIsSplit() async throws {
        let s = try await CategorizedInboxFixture.store()
        let m = SidebarModel(store: s)
        await m.load(accounts: both)
        XCTAssertEqual(m.unread["INBOX"], 6)
        m.mode = .messages
        await m.load(accounts: both)
        XCTAssertEqual(m.unread["INBOX"], 6)
    }

    func testTheInboxListFollowsEachAccountsRule() async throws {
        let s = try await CategorizedInboxFixture.store()
        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social, .promotions])
        let list = MailListModel(store: s)
        await list.load(inbox, accounts: both)
        XCTAssertEqual(Set(list.rows.map(\.threadID)), ["a-plain", "b-plain", "b-social", "b-promo"])
    }

    func testMessageModeInboxFollowsTheSameRule() async throws {
        let s = try await CategorizedInboxFixture.store()
        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social, .promotions])
        let list = MailListModel(store: s)
        list.mode = .messages
        await list.load(inbox, accounts: both)
        XCTAssertEqual(Set(list.rows.map(\.id)),
                       [.message("a-plain-m"),
                        .message(account: "second", id: "b-plain-m"),
                        .message(account: "second", id: "b-social-m"),
                        .message(account: "second", id: "b-promo-m")])
    }

    /// The second account keeps Social in its Inbox, so its Social mail must not ALSO appear here.
    func testACategoryListDrawsOnlyFromAccountsThatSplitIt() async throws {
        let s = try await CategorizedInboxFixture.store()
        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social])
        let list = MailListModel(store: s)
        await list.load(.category(.social), accounts: both)
        XCTAssertEqual(list.rows.map(\.threadID), ["a-social"])
    }

    /// Controller ruling, Task 3 (F6): the same narrowing, in MESSAGE mode. The brief's own test above
    /// only exercises conversation mode, and `messageSummaries(_:accounts:)`'s `.category` arm is a
    /// separate switch with its own narrowing to get right.
    func testACategoryListInMessageModeDrawsOnlyFromAccountsThatSplitIt() async throws {
        let s = try await CategorizedInboxFixture.store()
        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social])
        let list = MailListModel(store: s)
        list.mode = .messages
        await list.load(.category(.social), accounts: both)
        XCTAssertEqual(list.rows.map(\.id), [.message("a-social-m")])
    }

    /// Controller ruling, Task 3: after this task no route may reach `.category(.primary)` -- its store
    /// branch applies a global rule rather than a per-account one, and includes trashed mail. Every
    /// combination of scope and split configuration this fixture can produce must never surface it.
    func testTheSidebarNeverContainsThePrimaryCategoryRow() async throws {
        let s = try await CategorizedInboxFixture.store()
        let m = SidebarModel(store: s)
        let scopes: [Set<String>] = [both, [Account.migratedID], ["second"]]

        for scope in scopes {
            await m.load(accounts: scope)
            XCTAssertFalse((categoryRows(m) ?? []).contains(.category(.primary)),
                           "no account categorized, scope \(scope)")
        }

        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social])
        for scope in scopes {
            await m.load(accounts: scope)
            XCTAssertFalse((categoryRows(m) ?? []).contains(.category(.primary)),
                           "one account categorized, scope \(scope)")
        }

        try await CategorizedInboxFixture.categorize(s, "second", Set(MailCategory.splittable))
        for scope in scopes {
            await m.load(accounts: scope)
            XCTAssertFalse((categoryRows(m) ?? []).contains(.category(.primary)),
                           "every splittable tab categorized on both accounts, scope \(scope)")
        }

        try await CategorizedInboxFixture.uncategorize(s, Account.migratedID)
        for scope in scopes {
            await m.load(accounts: scope)
            XCTAssertFalse((categoryRows(m) ?? []).contains(.category(.primary)),
                           "one account turned back off, scope \(scope)")
        }
    }
}

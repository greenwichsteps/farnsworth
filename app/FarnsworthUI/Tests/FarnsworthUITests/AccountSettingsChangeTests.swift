import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-384: when Settings changes an account, the mailbox reloads everything drawn from the account
/// table, and a selected tab that no longer exists hands the selection back to the Inbox.
@MainActor
final class AccountSettingsChangeTests: XCTestCase {
    private let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")

    private func coordinator(_ s: MailStore) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        return c
    }

    private func categoryRows(_ c: MailboxCoordinator) -> [SidebarItem] {
        c.sidebar.sections.first { $0.id == "categories" }?.items ?? []
    }

    func testCategorizingAnAccountReloadsTheSidebarAndTheInbox() async throws {
        let s = try await CategorizedInboxFixture.store()
        let c = await coordinator(s)
        XCTAssertEqual(c.selection, inbox)
        XCTAssertEqual(c.list.rows.count, 6)
        XCTAssertEqual(categoryRows(c), [])

        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social, .promotions])
        await c.accountSettingsChanged()

        XCTAssertEqual(categoryRows(c), [.category(.social), .category(.promotions)])
        XCTAssertEqual(Set(c.list.rows.map(\.threadID)), ["a-plain", "b-plain", "b-social", "b-promo"])
        XCTAssertEqual(c.sidebar.unread["INBOX"], 4)
    }

    func testASelectedTabThatVanishesFallsBackToTheInbox() async throws {
        let s = try await CategorizedInboxFixture.store()
        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social])
        let c = await coordinator(s)
        await c.select(item: .category(.social))
        XCTAssertEqual(c.list.rows.map(\.threadID), ["a-social"])

        try await CategorizedInboxFixture.uncategorize(s, Account.migratedID)
        await c.accountSettingsChanged()

        XCTAssertEqual(c.selection, inbox)
        XCTAssertEqual(c.list.rows.count, 6)
    }

    /// The same vanishing, reached by narrowing the scope to an account that does not split the tab.
    func testNarrowingTheScopeAwayFromTheOnlyAccountThatSplitsATabLeavesIt() async throws {
        let s = try await CategorizedInboxFixture.store()
        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social])
        let c = await coordinator(s)
        await c.select(item: .category(.social))

        await c.setScope(.account("second"))

        XCTAssertEqual(c.selection, inbox)
        XCTAssertEqual(Set(c.list.rows.map(\.threadID)), ["b-plain", "b-social", "b-promo"])
    }

    /// And NOT when the tab survives the change: the fallback must not fire on every scope change.
    func testATabThatSurvivesTheScopeChangeIsKept() async throws {
        let s = try await CategorizedInboxFixture.store()
        try await CategorizedInboxFixture.categorize(s, Account.migratedID, [.social])
        try await CategorizedInboxFixture.categorize(s, "second", [.social])
        let c = await coordinator(s)
        await c.select(item: .category(.social))

        await c.setScope(.account("second"))

        XCTAssertEqual(c.selection, .category(.social))
        XCTAssertEqual(c.list.rows.map(\.threadID), ["b-social"])
    }
}

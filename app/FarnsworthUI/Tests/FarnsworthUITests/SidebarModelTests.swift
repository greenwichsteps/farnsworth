import XCTest
@testable import FarnsworthUI
import MailStore

@MainActor
final class SidebarModelTests: XCTestCase {
    private func store(_ labels: [Label]) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(labels)
        return s
    }

    func testSectionsSplitSystemCategoriesUserLabels() async throws {
        let s = try await store([
            Label(id: "INBOX", name: "INBOX", type: "system"),
            Label(id: "SENT", name: "SENT", type: "system"),
            Label(id: "Label_1", name: "Work", type: "user"),
            Label(id: "Label_2", name: "Alerts", type: "user"),
        ])
        let model = SidebarModel(store: s)
        await model.load(accounts: [Account.migratedID])

        let system = model.sections.first { $0.id == "system" }
        XCTAssertEqual(system?.items, [.systemLabel(id: "INBOX", name: "Inbox"),
                                       .systemLabel(id: "SENT", name: "Sent"),
                                       .allMail])   // All Mail sits after Sent, before Trash

        // GRE-384: category rows exist only for accounts with a Categorized Inbox, and none is here.
        XCTAssertNil(model.sections.first { $0.id == "categories" })

        let user = model.sections.first { $0.id == "labels" }
        XCTAssertEqual(user?.items, [.userLabel(UserLabel(account: Account.migratedID, labelID: "Label_2", name: "Alerts")),
                                     .userLabel(UserLabel(account: Account.migratedID, labelID: "Label_1", name: "Work"))])  // sorted by name
    }

    func testEmptySectionsAreOmitted() async throws {
        let s = try await store([Label(id: "INBOX", name: "INBOX", type: "system")])
        let model = SidebarModel(store: s)
        await model.load(accounts: [Account.migratedID])
        XCTAssertNil(model.sections.first { $0.id == "labels" })   // no user labels -> no section
    }

    func testAllMailAlwaysAppearsInSystemSection() async throws {
        // All Mail is not a Gmail label, so it is not gated on which labels synced.
        let s = try await store([Label(id: "Label_1", name: "Work", type: "user")])
        let model = SidebarModel(store: s)
        await model.load(accounts: [Account.migratedID])
        let system = model.sections.first { $0.id == "system" }
        XCTAssertEqual(system?.items, [.allMail])   // no system labels synced, All Mail still shows
    }

    func testSystemTabsInGmailOrderWhenAllSynced() async throws {
        let s = try await store([
            Label(id: "INBOX", name: "INBOX", type: "system"),
            Label(id: "STARRED", name: "STARRED", type: "system"),
            Label(id: "SENT", name: "SENT", type: "system"),
            Label(id: "DRAFT", name: "DRAFT", type: "system"),
            Label(id: "IMPORTANT", name: "IMPORTANT", type: "system"),
            Label(id: "SPAM", name: "SPAM", type: "system"),
            Label(id: "TRASH", name: "TRASH", type: "system"),
        ])
        let model = SidebarModel(store: s)
        await model.load(accounts: [Account.migratedID])
        let system = model.sections.first { $0.id == "system" }
        XCTAssertEqual(system?.items, [
            .systemLabel(id: "INBOX", name: "Inbox"),
            .systemLabel(id: "STARRED", name: "Starred"),
            .systemLabel(id: "SENT", name: "Sent"),
            .systemLabel(id: "DRAFT", name: "Drafts"),
            .allMail,
            .systemLabel(id: "IMPORTANT", name: "Important"),
            .systemLabel(id: "SPAM", name: "Spam"),
            .systemLabel(id: "TRASH", name: "Trash"),
        ])
    }

    func testLoadsUnreadCounts() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system")])
        try await s.upsertThreads([Thread(id: "t1"), Thread(id: "t2")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "t2", internalDate: Date(timeIntervalSince1970: 2)),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "m1", labelId: "INBOX"),
            MessageLabel(messageId: "m1", labelId: "UNREAD"),   // t1 unread
            MessageLabel(messageId: "m2", labelId: "INBOX"),     // t2 read
        ])
        let model = SidebarModel(store: s)
        await model.load(accounts: [Account.migratedID])
        XCTAssertEqual(model.unread["INBOX"], 1)
    }

    /// GRE-205 fix wave C2. `allLabels(accounts:)` can return the SAME label id from two different
    /// accounts -- a label's id is only unique WITHIN an account, and every account independently has
    /// its own user labels, so a coloured user label sharing an id across two accounts is the ordinary
    /// case, not a malformed response. `Dictionary(uniqueKeysWithValues:)` traps at runtime on a
    /// duplicate key, which would crash the sidebar on launch and every 15s tick with two accounts.
    func testLoadDoesNotCrashWhenTwoAccountsShareAColouredUserLabelId() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "second"))
        try await s.upsertLabels([
            Label(id: "INBOX", name: "INBOX", type: "system", accountId: Account.migratedID),
            Label(id: "INBOX", name: "INBOX", type: "system", accountId: "second"),
            Label(id: "Label_1", name: "Work", type: "user", bgColor: "#111111", accountId: Account.migratedID),
            Label(id: "Label_1", name: "Personal", type: "user", bgColor: "#222222", accountId: "second"),
        ])
        let model = SidebarModel(store: s)

        await model.load(accounts: [Account.migratedID, "second"])   // must not trap

        // Each account's label keeps ITS OWN colour: the shared id is two labels, not one.
        XCTAssertEqual(model.colour(for: UserLabel(account: Account.migratedID, labelID: "Label_1", name: "Work")), "#111111")
        XCTAssertEqual(model.colour(for: UserLabel(account: "second", labelID: "Label_1", name: "Personal")), "#222222")
    }

    func testMessageModeCountsUnreadMessages() async throws {
        // Fails if `load()` ignores `mode`: the badge would stay at one conversation.
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "t1", internalDate: Date(timeIntervalSince1970: 2)),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "m1", labelId: "INBOX"), MessageLabel(messageId: "m1", labelId: "UNREAD"),
            MessageLabel(messageId: "m2", labelId: "INBOX"), MessageLabel(messageId: "m2", labelId: "UNREAD"),
        ])
        let model = SidebarModel(store: s)
        await model.load(accounts: [Account.migratedID])
        XCTAssertEqual(model.unread["INBOX"], 1, "conversations: one thread")

        model.mode = .messages
        await model.load(accounts: [Account.migratedID])

        XCTAssertEqual(model.unread["INBOX"], 2, "messages: two")
    }

    // MARK: nested labels (founder, 2026-11-24: "just build it like gmail")

    private func nestedStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([
            Label(id: "UNREAD", name: "UNREAD", type: "system"),
            Label(id: "L_t2", name: "Travel 2", type: "user"),
            Label(id: "L_lis", name: "Travel/Lisbon", type: "user"),
            Label(id: "L_t", name: "Travel", type: "user"),
            Label(id: "L_w", name: "Work", type: "user"),
        ])
        try await s.upsertThreads([Thread(id: "t1"), Thread(id: "t2"), Thread(id: "t3")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "t2", internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "m3", threadId: "t3", internalDate: Date(timeIntervalSince1970: 3)),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "m1", labelId: "L_t"), MessageLabel(messageId: "m1", labelId: "UNREAD"),
            MessageLabel(messageId: "m2", labelId: "L_lis"), MessageLabel(messageId: "m2", labelId: "UNREAD"),
            MessageLabel(messageId: "m3", labelId: "L_lis"), MessageLabel(messageId: "m3", labelId: "UNREAD"),
        ])
        return s
    }

    func testNestedLabelsFormATree() async throws {
        let model = SidebarModel(store: try await nestedStore())
        await model.load(accounts: [Account.migratedID])
        XCTAssertEqual(model.labelTree.map(\.title), ["Travel", "Travel 2", "Work"])
        XCTAssertEqual(model.labelTree.first?.children.map(\.title), ["Lisbon"])
    }

    /// Go menu numbering, Move to and every other flat reader must list labels in the order drawn,
    /// a child right after its parent, or ⌘-digits and menus disagree with the sidebar.
    func testTheFlatLabelListFollowsTheTree() async throws {
        let model = SidebarModel(store: try await nestedStore())
        await model.load(accounts: [Account.migratedID])
        XCTAssertEqual(model.userLabels.map(\.name), ["Travel", "Travel/Lisbon", "Travel 2", "Work"])
    }

    /// A folded parent carries its children's unread, so unread mail is never hidden by folding;
    /// unfolded, each row shows its own.
    func testAFoldedParentsBadgeIncludesItsChildren() async throws {
        let model = SidebarModel(store: try await nestedStore())
        await model.load(accounts: [Account.migratedID])
        let travel = try XCTUnwrap(model.labelTree.first)
        XCTAssertEqual(model.unreadCount(for: travel, folded: false), 1)
        XCTAssertEqual(model.unreadCount(for: travel, folded: true), 3)
        XCTAssertEqual(model.unreadCount(for: travel.children[0], folded: true), 2, "a leaf has nothing to fold")
    }
}

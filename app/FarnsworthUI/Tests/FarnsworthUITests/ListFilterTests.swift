import XCTest
@testable import FarnsworthUI
import MailStore

/// Narrowing the list to unread or starred mail (GRE-204).
final class ListFilterRuleTests: XCTestCase {
    private func row(_ id: String, unread: Bool = false, starred: Bool = false) -> MailRow {
        MailRow(id: .thread(id), threadID: id, participants: [], subject: "S", snippet: "s",
                date: "now", isUnread: unread, isStarred: starred, isInInbox: true,
                chips: [], messageCount: 1)
    }

    func testAllKeepsEverything() {
        let rows = [row("a"), row("b", unread: true)]
        XCTAssertEqual(ListFilter.all.apply(to: rows, keeping: []).map(\.threadID), ["a", "b"])
    }

    func testUnreadAndStarredNarrowToTheirOwnRows() {
        let rows = [row("a"), row("b", unread: true), row("c", starred: true),
                    row("d", unread: true, starred: true)]
        XCTAssertEqual(ListFilter.unread.apply(to: rows, keeping: []).map(\.threadID), ["b", "d"])
        XCTAssertEqual(ListFilter.starred.apply(to: rows, keeping: []).map(\.threadID), ["c", "d"])
    }

    /// The reason `keeps` takes the selection at all. Opening an unread conversation MARKS IT READ,
    /// so under "Unread Only" the row would vanish from under the reader and take the pane with it.
    func testTheSelectedRowSurvivesEvenWhenItNoLongerMatches() {
        let opened = row("a")   // read, because opening it read it
        let kept = ListFilter.unread.apply(to: [opened, row("b", unread: true)],
                                           keeping: [.thread("a")])
        XCTAssertEqual(kept.map(\.threadID), ["a", "b"],
                       "the row being read was filtered out from under the reader")
    }

    /// And it leaves as soon as you move on, which is what makes it a filter rather than a leak.
    func testItLeavesOnceTheSelectionMovesOn() {
        let kept = ListFilter.unread.apply(to: [row("a"), row("b", unread: true)],
                                           keeping: [.thread("b")])
        XCTAssertEqual(kept.map(\.threadID), ["b"])
    }

    /// "3 conversations" in an Inbox holding forty is indistinguishable from an Inbox holding three.
    func testTheTitleSaysWhenAFilterIsNarrowingTheView() {
        let plain = MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"), rowCount: 3,
                                    isSearching: false, truncatedAt: nil, mode: .conversations)
        XCTAssertEqual(plain.detail, "3 conversations")

        let filtered = MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"), rowCount: 3,
                                       isSearching: false, truncatedAt: nil, mode: .conversations,
                                       filter: .unread)
        XCTAssertEqual(filtered.detail, "3 conversations, unread")
    }
}

/// The filter against a real store and a real coordinator.
@MainActor
final class ListFilterTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "UNREAD", "STARRED"].map { Label(id: $0, name: $0, type: "system") })
        for (i, flags) in [("1", ["INBOX"]), ("2", ["INBOX", "UNREAD"]),
                           ("3", ["INBOX", "STARRED"]), ("4", ["INBOX", "UNREAD", "STARRED"])] {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@x.com",
                                                subject: "S\(i)", snippet: "hi",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)!))])
            try await s.upsertMessageLabels(flags.map { MessageLabel(messageId: "m\(i)", labelId: $0) })
        }
        return s
    }

    private func inbox() async throws -> MailboxCoordinator {
        let c = MailboxCoordinator(store: try await store())
        await c.start()
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        return c
    }

    func testFilteringNarrowsTheMailboxAndClearingItRestores() async throws {
        let c = try await inbox()
        XCTAssertEqual(c.list.rows.count, 4)

        await c.setListFilter(.unread)
        XCTAssertEqual(c.list.rows.map(\.threadID).sorted(), ["t2", "t4"])

        await c.setListFilter(.starred)
        XCTAssertEqual(c.list.rows.map(\.threadID).sorted(), ["t3", "t4"])

        await c.setListFilter(.all)
        XCTAssertEqual(c.list.rows.count, 4)
    }

    /// The filter is a view, not a query, so it has to survive every path that rebuilds rows — a
    /// background sync's reload most of all, which is the one that fires without the user doing
    /// anything and would silently undo the filter.
    func testTheFilterSurvivesASync() async throws {
        let c = try await inbox()
        await c.setListFilter(.unread)
        XCTAssertEqual(c.list.rows.count, 2)

        await c.syncNow(reconcilingLabels: false)

        XCTAssertEqual(c.list.rows.count, 2, "a sync's reload dropped the filter")
    }

    /// Moving to another mailbox keeps the filter, which is what Apple Mail and another Mac mail app do: it is
    /// a way of working, not a property of one folder.
    func testTheFilterFollowsYouBetweenMailboxes() async throws {
        let c = try await inbox()
        await c.setListFilter(.starred)
        await c.select(item: .allMail)
        XCTAssertEqual(c.list.rows.map(\.threadID).sorted(), ["t3", "t4"])
    }

    /// Opening an unread conversation marks it read. Under "Unread Only" that used to mean the row
    /// disappeared while it was being read.
    func testOpeningAConversationUnderUnreadOnlyDoesNotDeleteItFromUnderYou() async throws {
        let c = try await inbox()
        await c.setListFilter(.unread)
        XCTAssertTrue(c.list.rows.contains { $0.threadID == "t2" })

        await c.select(.thread("t2"))

        XCTAssertTrue(c.list.rows.contains { $0.threadID == "t2" },
                      "the conversation being read vanished from the list")
        XCTAssertFalse(c.reading.messages.isEmpty, "and took the reading pane with it")
    }
}

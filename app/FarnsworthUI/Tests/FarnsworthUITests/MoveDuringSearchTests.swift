import XCTest
@testable import FarnsworthUI
import MailStore

/// Move to during a search (review 2-actions-undo #5). Move takes the rows out of the mailbox being
/// viewed (GRE-392), and a search of All Mail is not that mailbox, though `selection` still names the
/// label viewed before the search.
@MainActor
final class MoveDuringSearchTests: XCTestCase {
    private let a = Account.migratedID
    private var work: UserLabel { UserLabel(account: a, labelID: "Label_W", name: "Work") }
    private var personal: UserLabel { UserLabel(account: a, labelID: "Label_P", name: "Personal") }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "Label_W", name: "Work", type: "user"),
                                  Label(id: "Label_P", name: "Personal", type: "user")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com", subject: "lunch",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m1", labelId: "Label_W")])
        return s
    }

    private func coordinator(_ s: MailStore) async -> MailboxCoordinator {
        let search = SearchTests.FakeSearch()
        await search.setResult(["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        await c.select(item: .userLabel(work))
        return c
    }

    func testMovingAnAllMailSearchHitLeavesTheLabelViewedBeforeTheSearch() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.searchScope = .allMail
        await c.submitSearch("lunch")

        await c.move([.thread("t1")], to: personal)

        let labels = try await s.labelIDs(forMessage: "m1", accountId: a)
        XCTAssertEqual(labels, ["Label_P", "Label_W"],
                       "a search of All Mail moved the hit out of the label viewed before it")
    }

    /// A search scoped to the label IS that mailbox, so a move there still takes the label off.
    func testMovingAHitOfASearchScopedToTheLabelTakesTheLabelOff() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.searchScope = .currentMailbox
        await c.submitSearch("lunch")

        await c.move([.thread("t1")], to: personal)

        let labels = try await s.labelIDs(forMessage: "m1", accountId: a)
        XCTAssertEqual(labels, ["Label_P"])
    }
}

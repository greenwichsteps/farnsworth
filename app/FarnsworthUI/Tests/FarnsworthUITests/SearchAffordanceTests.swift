import XCTest
@testable import FarnsworthUI
import MailStore

/// What the user can TELL about a search (GRE-436).
///
/// The issue's complaint was that several distinct states rendered identically: no results, an empty
/// mailbox, a failed search, a truncated search, and a query in flight. Each of these pins one of
/// them apart from the others.
@MainActor
final class SearchAffordanceTests: XCTestCase {
    actor FakeFlush: MutationFlushing { func flush() async -> FlushOutcome { FlushOutcome() } }
    actor TestSync: MailSyncing {
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
        func delta() async -> [AccountSyncFailure] { [] }
        func reconcileLabels() async -> [AccountSyncFailure] { [] }
    }
    struct Hit: Searching {
        let ids: [String]
        let truncatedAt: Int?
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            SearchOutcome(messages: ids.map { MessageRef(accountId: Account.migratedID, id: $0) }, truncatedAt: truncatedAt)
        }
    }
    /// GRE-585: the shape `LiveSearch` reports when an account's Gmail half failed but its local half
    /// answered: the local hits AND the failure, together.
    struct GmailDown: Searching {
        let ids: [String]
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            SearchOutcome(messages: ids.map { MessageRef(accountId: Account.migratedID, id: $0) },
                          failures: localOnly ? [] : [AccountSyncFailure(accountId: Account.migratedID,
                                                                         email: "a@b.com", message: "HTTP 503")])
        }
    }
    struct Broken: Searching {
        struct Boom: Error {}
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome { throw Boom() }
    }
    /// Holds a search open so a test can observe the IN-FLIGHT state, which is otherwise invisible:
    /// an instant search sets `.running` and `.idle` before any assertion can run. `release` works
    /// whether it arrives before or after the gate, so a test never has to guess how many yields it
    /// takes to get there.
    actor Gated: Searching {
        private var cont: CheckedContinuation<Void, Never>?
        private var released = false
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            if !released { await withCheckedContinuation { cont = $0 } }
            return SearchOutcome(messages: [], truncatedAt: nil)
        }
        func release() { released = true; cont?.resume(); cont = nil }
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])
        return s
    }

    private func coordinator(_ s: MailStore, _ search: any Searching) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, flush: FakeFlush(), sync: TestSync(), search: search)
        await c.start()
        return c
    }

    // MARK: the field and the list cannot disagree

    /// The concrete bug in the issue: the rows said Inbox and the field said "invoice", and
    /// `.onChange` could not correct it because the text had not changed.
    func testPickingAMailboxClearsTheSearchField() async throws {
        let s = try await store()
        let c = await coordinator(s, Hit(ids: ["m1"], truncatedAt: nil))
        await c.submitSearch("invoice")
        c.updateSearchQuery("invoice")
        XCTAssertEqual(c.searchQuery, "invoice")

        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))

        XCTAssertEqual(c.searchQuery, "", "the field kept a query the list no longer reflects")
        XCTAssertFalse(c.isSearching)
    }

    /// The inverse, and the reason the field is NOT cleared wherever search mode ends: deleting down
    /// to one character runs `clearSearch`, and emptying the box under the user's cursor as they type
    /// the second one would be its own bug.
    func testTypingBelowTheSearchThresholdLeavesTheFieldAlone() async throws {
        let s = try await store()
        let c = await coordinator(s, Hit(ids: ["m1"], truncatedAt: nil))

        c.updateSearchQuery("i")
        await c.searchAsYouType("i")

        XCTAssertEqual(c.searchQuery, "i", "the field emptied itself while the user was typing")
    }

    // MARK: the states the user could not tell apart

    /// A failed search deliberately leaves the previous rows, so the ONLY way to tell it from nothing
    /// happening is if something says so.
    func testAFailedSearchSaysSoRatherThanLookingLikeNothingHappened() async throws {
        let s = try await store()
        let c = await coordinator(s, Broken())

        await c.submitSearch("anything")

        XCTAssertEqual(c.searchActivity, .failed)
        let title = MailboxTitle.of(selection: c.selection, rowCount: c.list.rows.count,
                                    isSearching: c.isSearching, truncatedAt: c.searchTruncatedAt,
                                    mode: c.listMode, activity: c.searchActivity, query: c.searchQuery)
        XCTAssertEqual(title.detail, "Search failed")
    }

    /// GRE-585. Gmail's half failed and the local half found m1: the row stays, and the title says the
    /// search covered this Mac only. It used to empty the list under "No results for ...", which
    /// claims Gmail answered with nothing.
    func testAFailedGmailHalfKeepsTheLocalRowsAndSaysSo() async throws {
        let s = try await store()
        let c = await coordinator(s, GmailDown(ids: ["m1"]))
        await c.searchAsYouType("budget")
        XCTAssertEqual(c.list.rows.count, 1, "sanity: typing showed the local hit")

        await c.submitSearch("budget")

        XCTAssertEqual(c.list.rows.count, 1, "the local results were wiped when Gmail failed")
        XCTAssertTrue(c.searchGmailFailed)
        let title = MailboxTitle.of(selection: c.selection, rowCount: c.list.rows.count,
                                    isSearching: c.isSearching, truncatedAt: c.searchTruncatedAt,
                                    mode: c.listMode, activity: c.searchActivity, query: c.searchQuery,
                                    searchPlace: c.searchPlace, gmailFailed: c.searchGmailFailed)
        XCTAssertEqual(title.detail, "1 result on this Mac only. Couldn't search Gmail.")

        // As-you-type is local by nature and makes no claim about Gmail, so it clears the note.
        await c.searchAsYouType("budge")
        XCTAssertFalse(c.searchGmailFailed, "a local search kept a Gmail failure it never asked about")
    }

    /// And a later successful search must clear that, or the app claims a failure forever.
    func testASuccessfulSearchClearsAPreviousFailure() async throws {
        let s = try await store()
        let c = await coordinator(s, Broken())
        await c.submitSearch("anything")
        XCTAssertEqual(c.searchActivity, .failed)

        let ok = MailboxCoordinator(store: s, flush: FakeFlush(), sync: TestSync(),
                                    search: Hit(ids: ["m1"], truncatedAt: nil))
        await ok.start()
        await ok.submitSearch("invoice")

        XCTAssertEqual(ok.searchActivity, .idle)
    }

    /// The Enter search reaches Gmail, so it is worth announcing. Observed WHILE IN FLIGHT: an
    /// instant search passes through `.running` and back to `.idle` before any assertion could run,
    /// which is why the first version of this pair was vacuous and a mutation caught it.
    func testTheEnterSearchAnnouncesItselfWhileInFlight() async throws {
        let s = try await store()
        let gate = Gated()
        let c = await coordinator(s, gate)

        let submit = Task { await c.submitSearch("invoice") }
        var waited = 0
        while c.searchActivity != .running, waited < 2000 {
            try? await Task.sleep(for: .milliseconds(1)); waited += 1
        }
        XCTAssertEqual(c.searchActivity, .running, "a query on the wire said nothing")

        await gate.release()
        await submit.value
        XCTAssertEqual(c.searchActivity, .idle, "it never stopped claiming to be searching")
    }

    /// Typing is local FTS with no network in it, so announcing it would flicker "Searching…" on
    /// every keystroke for work that is already done.
    func testTypingNeverAnnouncesItselfAsInFlight() async throws {
        let s = try await store()
        let gate = Gated()
        let c = await coordinator(s, gate)

        let typing = Task { await c.searchAsYouType("invoice") }
        try? await Task.sleep(for: .milliseconds(50))   // long enough to have reached the gate

        XCTAssertEqual(c.searchActivity, .idle, "typing announced a round trip it does not make")
        await gate.release()
        await typing.value
    }
}

/// The title's own wording, with no coordinator in sight.
final class SearchTitleTests: XCTestCase {
    private func title(rowCount: Int, isSearching: Bool = true, truncatedAt: Int? = nil,
                       activity: MailboxCoordinator.SearchActivity = .idle,
                       query: String = "invoice") -> MailboxTitle {
        MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"), rowCount: rowCount,
                        isSearching: isSearching, truncatedAt: truncatedAt, mode: .conversations,
                        activity: activity, query: query)
    }

    /// Item 1: an empty search and an empty mailbox were the same empty pane.
    func testZeroResultsNamesTheQuery() {
        XCTAssertEqual(title(rowCount: 0).detail, "No results for “invoice”")
    }

    /// An empty mailbox says something else entirely, which is the whole point.
    func testAnEmptyMailboxDoesNotLookLikeAFailedSearch() {
        let t = title(rowCount: 0, isSearching: false, query: "")
        XCTAssertEqual(t.name, "Inbox")
        XCTAssertEqual(t.detail, "No conversations")
    }

    /// Item 2, and the sharp one: `LiveSearch` truncates newest-first and nothing else admits it.
    func testTruncationOutranksTheRowCount() {
        XCTAssertEqual(title(rowCount: 200, truncatedAt: 200).detail, "First 200 matches")
    }

    /// The last ATTEMPT outranks what the rows are, because the rows are the thing the user can
    /// already see and the attempt is not.
    func testAFailureOutranksAStaleResultCount() {
        XCTAssertEqual(title(rowCount: 12, activity: .failed).detail, "Search failed")
    }

    /// GRE-585: "No results" means both halves answered with nothing. When Gmail could not be asked,
    /// the title says the search covered this Mac only, with or without local hits.
    func testAFailedGmailHalfIsNeverReadAsNoResults() {
        func failed(_ rows: Int) -> String {
            MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"), rowCount: rows,
                            isSearching: true, truncatedAt: nil, mode: .conversations, query: "invoice",
                            searchPlace: "All Mail", gmailFailed: true).detail
        }
        XCTAssertEqual(failed(0), "No results on this Mac. Couldn't search Gmail.")
        XCTAssertEqual(failed(3), "3 results on this Mac only. Couldn't search Gmail.")
    }

    func testAQueryInFlightSaysSo() {
        XCTAssertEqual(title(rowCount: 0, activity: .running).detail, "Searching…")
    }

    /// A failure while the rows are still the MAILBOX keeps the mailbox's name, because that is what
    /// is on screen. Only the detail line reports the search.
    func testAFailureFromTheMailboxKeepsTheMailboxName() {
        let t = title(rowCount: 3, isSearching: false, activity: .failed)
        XCTAssertEqual(t.name, "Inbox")
        XCTAssertEqual(t.detail, "Search failed")
    }
}

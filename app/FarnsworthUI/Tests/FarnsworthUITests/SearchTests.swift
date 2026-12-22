import XCTest
@testable import FarnsworthUI
import MailStore

@MainActor
final class SearchTests: XCTestCase {
    /// Records what it was asked, so the tests can assert local-live vs server-on-Enter rather than
    /// just the results.
    actor FakeSearch: Searching {
        private(set) var calls: [(query: String, localOnly: Bool, accounts: Set<String>)] = []
        var result: [MessageRef] = []
        var truncatedAt: Int?
        /// Single-account convenience: every test but the cross-account one below runs against `store()`'s
        /// one-account fixture, so a bare id is unambiguous there.
        func setResult(_ ids: [String]) { result = ids.map { MessageRef(accountId: Account.migratedID, id: $0) } }
        /// For a hit that came from a specific (possibly non-migrated) account.
        func setResult(_ refs: [MessageRef]) { result = refs }
        func setTruncatedAt(_ n: Int?) { truncatedAt = n }
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            calls.append((query, localOnly, accounts))
            return SearchOutcome(messages: result, truncatedAt: truncatedAt)
        }
    }

    /// A search that can be held in flight, so a test can fire a second one while the first is still
    /// running (GRE-438). Mirrors `CommitGate` in the reading-pane race tests.
    actor GatedSearch: Searching {
        private(set) var calls: [String] = []
        /// ALL waiters, not one. A single continuation is overwritten by each concurrent caller, so
        /// `release()` frees only the last and the rest hang the suite forever, which is exactly what
        /// this test double did on its first outing.
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var holding = true
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            calls.append(query)
            if holding { await withCheckedContinuation { waiters.append($0) } }
            return SearchOutcome(messages: [], truncatedAt: nil)
        }
        func release() {
            holding = false
            for w in waiters { w.resume() }
            waiters = []
        }
        /// Bounded. An unbounded wait turns a broken expectation into a hung suite rather than a
        /// failure, which is the GRE-270 lesson.
        func waitUntilCalled(count: Int) async -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while calls.count < count {
                if Date() > deadline { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }
    }

    struct ThrowingSearch: Searching {
        struct Boom: Error {}
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome { throw Boom() }
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1"), Thread(id: "t2")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "a@b.com", subject: "Invoice",
                    internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "m2", threadId: "t2", sender: "c@d.com", subject: "Lunch",
                    internalDate: Date(timeIntervalSince1970: 200)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "INBOX")])
        return s
    }

    func testTypingRunsTheLocalIndexOnly() async throws {
        // Local FTS is cheap and offline; the Gmail query has quota. Typing must never hit the network.
        let s = try await store()
        let search = FakeSearch()
        await search.setResult(["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()

        await c.searchAsYouType("inv")

        let calls = await search.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls[0].localOnly, "typing must not run the server query")
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")])
    }

    func testSubmitRunsTheFullHybridQuery() async throws {
        let s = try await store()
        let search = FakeSearch()
        await search.setResult(["m2", "m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()

        await c.submitSearch("lunch")

        let calls = await search.calls
        XCTAssertEqual(calls.last?.localOnly, false, "Enter must run the server query too")
        XCTAssertEqual(Set(c.list.rows.map(\.id)), [.thread("t1"), .thread("t2")])
    }

    func testResultsAreOrderedByTheStoreNotTheMatcher() async throws {
        // The seam returns ids in match order; recency ordering is `threadSummaries(ids:)`'s job.
        let s = try await store()
        let search = FakeSearch()
        await search.setResult(["m1", "m2"])          // oldest first
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()

        await c.submitSearch("mail")

        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t2"), .thread("t1")], "newest first")
    }

    /// GRE-205. A search scoped to one account must not show the other account's mail, and the
    /// coordinator must tell the seam which account is in scope rather than leaving it to infer one.
    /// `FakeSearch` returns ids from BOTH accounts here, as an unscoped search engine would, so the
    /// test forces the SCOPING, not merely the row-building layer's own account filter, to be what
    /// keeps the other account's hit out.
    func testASearchScopedToOneAccountReturnsOnlyThatAccountsRows() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "INBOX", name: "INBOX", type: "system", accountId: "second")])
        try await s.upsertThreads([Thread(id: "t-primary"), Thread(id: "t-second", accountId: "second")])
        try await s.upsertMessages([
            Message(id: "m-primary", threadId: "t-primary", sender: "a@x.com", subject: "Invoice",
                    internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "m-second", threadId: "t-second", sender: "b@x.com", subject: "Invoice",
                    internalDate: Date(timeIntervalSince1970: 200), accountId: "second"),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m-primary", labelId: "INBOX"),
                                         MessageLabel(messageId: "m-second", labelId: "INBOX", accountId: "second")])
        let search = FakeSearch()
        // As an unscoped engine would return both -- each still correctly tagged with the account it
        // actually matched in, since that is what a real engine reading store rows would always do.
        await search.setResult([MessageRef(accountId: Account.migratedID, id: "m-primary"),
                                MessageRef(accountId: "second", id: "m-second")])
        let c = MailboxCoordinator(store: s, search: search, scopeDefaults: .transient())
        await c.start()
        await c.setScope(.account("second"))

        await c.submitSearch("invoice")

        let calls = await search.calls
        XCTAssertEqual(calls.last?.accounts, ["second"],
                       "the coordinator did not pass the sidebar's scope through to the search seam")
        XCTAssertEqual(c.list.rows.map(\.id), [.thread(account: "second", id: "t-second")],
                       "a search scoped to the second account still showed the first account's mail")
    }

    func testClearingRestoresTheSelectedMailbox() async throws {
        let s = try await store()
        let search = FakeSearch()
        await search.setResult(["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        let mailboxRows = c.list.rows.map(\.id)
        await c.submitSearch("invoice")
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")])

        await c.clearSearch()

        XCTAssertFalse(c.isSearching)
        XCTAssertEqual(c.list.rows.map(\.id), mailboxRows, "back to the mailbox that was selected")
    }

    func testEmptyQueryClearsRatherThanSearchingForNothing() async throws {
        let s = try await store()
        let search = FakeSearch()
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        let mailboxRows = c.list.rows.map(\.id)

        await c.searchAsYouType("   ")

        let calls = await search.calls
        XCTAssertTrue(calls.isEmpty, "a blank query is not a search")
        XCTAssertFalse(c.isSearching)
        XCTAssertEqual(c.list.rows.map(\.id), mailboxRows)
    }

    func testAFailedSearchDoesNotWipeTheList() async throws {
        // Offline, or a Gmail error. Showing an empty list would read as "no matches", which is a lie.
        let s = try await store()
        let c = MailboxCoordinator(store: s, search: ThrowingSearch())
        await c.start()
        let mailboxRows = c.list.rows.map(\.id)

        await c.submitSearch("anything")

        XCTAssertEqual(c.list.rows.map(\.id), mailboxRows, "a failed search must not look like zero results")
    }

    /// A search whose network/index call is overtaken by the next action. A HELD query parks until the test
    /// releases it, and `arrived` says it reached the network: the tests order their steps with these, not
    /// with an 80 ms delay and a 10 ms sleep, which a slow CI runner could reorder.
    actor SlowSearch: Searching {
        private var held: Set<String> = []
        private var results: [String: [String]] = [:]
        private var parked: [CheckedContinuation<Void, Never>] = []
        private(set) var arrived: Set<String> = []
        func configure(query: String, held: Bool, result: [String]) {
            if held { self.held.insert(query) }
            results[query] = result
        }
        func release() { held = []; parked.forEach { $0.resume() }; parked = [] }
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            arrived.insert(query)
            if held.contains(query) { await withCheckedContinuation { parked.append($0) } }
            return SearchOutcome(messages: (results[query] ?? []).map { MessageRef(accountId: Account.migratedID, id: $0) })
        }
    }

    /// Polls for up to 10 s until the query reached the search.
    private func waitUntilArrived(_ search: SlowSearch, _ query: String) async throws {
        for _ in 0..<1000 where await !search.arrived.contains(query) { try await Task.sleep(for: .milliseconds(10)) }
        let arrived = await search.arrived.contains(query)
        XCTAssertTrue(arrived, "'\(query)' never reached the search")
    }

    func testAStaleKeystrokeDoesNotOverwriteNewerResults() async throws {
        // Typing fires one search per keystroke. "inv" is slow and "invoice" is fast, so "inv"
        // resolves LAST — and without a generation guard the list would end up showing results for a
        // prefix the user has already typed past.
        let s = try await store()
        let search = SlowSearch()
        await search.configure(query: "inv", held: true, result: ["m1", "m2"])
        await search.configure(query: "invoice", held: false, result: ["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()

        let slow = Task { await c.searchAsYouType("inv") }
        try await waitUntilArrived(search, "inv")   // "inv" is on the wire
        await c.searchAsYouType("invoice")            // "invoice" lands first
        await search.release()                        // then the stale "inv" answers
        await slow.value

        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")], "the stale 'inv' result overwrote 'invoice'")
    }

    // MARK: - list-mode invariant
    //
    // The hole the whole suite had: every other test checks that a search produces the RIGHT rows, and
    // none checked that the rows SURVIVE anything. `isSearching` was tracked in four places and read in
    // one, so every `list.load(selection)` quietly reloaded the sidebar mailbox over the results.

    private func searched(_ store: MailStore) async throws -> MailboxCoordinator {
        let search = FakeSearch()
        await search.setResult(["m1"])
        let c = MailboxCoordinator(store: store, search: search)
        await c.start()
        await c.submitSearch("invoice")
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")], "precondition: results are showing")
        return c
    }

    func testBackgroundSyncDoesNotWipeSearchResults() async throws {
        // The focused SyncScheduler fires syncNow() every 15s, so this happened on its own while the
        // user was still reading the results.
        let c = try await searched(try await store())

        await c.syncNow(reconcilingLabels: false)

        XCTAssertTrue(c.isSearching)
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")], "a background sync replaced the results with the mailbox")
    }

    func testRefreshDoesNotWipeSearchResults() async throws {
        let c = try await searched(try await store())

        await c.refresh()

        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")])
    }

    func testTriagingAResultDoesNotWipeSearchResults() async throws {
        // Archiving from a result row must leave the thread in the results — Gmail does the same.
        let c = try await searched(try await store())

        await c.toggleStar(.thread("t1"))

        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")], "a triage replaced the results with the mailbox")
    }

    func testOpeningAnUnreadResultDoesNotWipeSearchResults() async throws {
        // The most common search interaction, and the fastest way to meet the bug: opening an unread
        // hit fires mark-read-on-open, which goes through the same applyStoreChange.
        let s = try await store()
        try await s.upsertLabels([Label(id: "UNREAD", name: "UNREAD", type: "system")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "UNREAD")])
        let c = try await searched(s)
        XCTAssertTrue(try XCTUnwrap(c.list.rows.first).isUnread, "precondition: the hit is unread")

        await c.select(.thread("t1"))

        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")], "opening the hit replaced the results with the mailbox")
    }

    /// Kept after GRE-479 deleted the Drafts routing this was written against. The hazard it guarded is
    /// gone by construction now (nothing reads the selected mailbox to decide where a click lands), but
    /// the invariant it asserts is still the one that matters: a search hit opens in the reading pane and
    /// is never treated as a draft to edit. It cost real damage once, so it keeps its place.
    func testClickingASearchHitWhileDraftsIsSelectedOpensTheReadingPaneNotCompose() async throws {
        // The original defect: `isDraftsMailbox` read `selection`, which search never changes, so with
        // Drafts selected EVERY search hit routed to compose. Downstream that did not merely misnavigate,
        // it wrote: prefill found no DRAFT-labelled message, fell back to an ordinary one, and if that
        // message had no attachments the 2s autosave CREATED A GMAIL DRAFT copying it.
        let s = try await store()
        try await s.upsertLabels([Label(id: "DRAFT", name: "DRAFT", type: "system")])
        let search = FakeSearch()
        await search.setResult(["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        await c.select(item: .systemLabel(id: "DRAFT", name: "Drafts"))
        await c.submitSearch("invoice")

        c.selectFromList(.thread("t1"))

        XCTAssertEqual(c.selectedTarget, .thread("t1"), "a search hit must open in the reading pane")
        XCTAssertNil(c.composeIntent, "a search hit must never be treated as a draft to edit")
    }

    func testASingleCharacterIsNotSearchedAsYouType() async throws {
        // One character prefix-matches most of an index — the reviewer measured `"a"*` hitting 128,766
        // messages on a synthetic 200k mailbox. It is also not yet a query anyone means. Enter is
        // different: that is explicit intent, and the server half is capped (review I-5).
        let s = try await store()
        let search = FakeSearch()
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        let mailboxRows = c.list.rows.map(\.id)

        await c.searchAsYouType("a")

        let calls = await search.calls
        XCTAssertTrue(calls.isEmpty, "one keystroke must not hit the index")
        XCTAssertFalse(c.isSearching)
        XCTAssertEqual(c.list.rows.map(\.id), mailboxRows)
    }

    func testTwoCharactersDoSearchAsYouType() async throws {
        // The boundary in the other direction: the minimum must not be so eager that real prefixes die.
        let s = try await store()
        let search = FakeSearch()
        await search.setResult(["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()

        await c.searchAsYouType("in")

        let calls = await search.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")])
    }

    func testEnterHonoursASingleCharacter() async throws {
        let s = try await store()
        let search = FakeSearch()
        await search.setResult(["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()

        await c.submitSearch("a")

        let calls = await search.calls
        XCTAssertEqual(calls.count, 1, "pressing Enter is explicit intent, not an accident of typing")
        XCTAssertEqual(calls.first?.localOnly, false)
    }

    func testSearchRowsBuildsWithoutAssigning() async throws {
        // The property the I-2 guard rests on. If fetching also assigns, the coordinator cannot put its
        // generation check adjacent to the assignment, and two searches race to write `rows`.
        let s = try await store()
        let model = MailListModel(store: s)
        await model.load(.systemLabel(id: "INBOX", name: "Inbox"), accounts: [Account.migratedID])
        let before = model.rows.map(\.id)

        let built = await model.searchRows(messages: [MessageRef(accountId: Account.migratedID, id: "m1")],
                                           accounts: [Account.migratedID])

        XCTAssertEqual(built.map(\.id), [.thread("t1")], "it should still build the right rows")
        XCTAssertEqual(model.rows.map(\.id), before, "searchRows assigned to the list instead of returning")
    }

    // MARK: - superseding an in-flight search (review I-1)
    //
    // `searchGeneration` was bumped only inside `runSearch`, so nothing else could supersede a search
    // already on the wire. Both of these leave the user staring at results they explicitly dismissed.

    func testClearingSupersedesASearchStillOnTheWire() async throws {
        // The no-race version of I-1, and the nastier one: `clearSearch` returned at its
        // `guard isSearching` because the search had not landed YET, so nothing was superseded and the
        // search then switched search mode ON against a field the user had already emptied.
        let s = try await store()
        let search = SlowSearch()
        await search.configure(query: "slow", held: true, result: ["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        let mailboxRows = c.list.rows.map(\.id)

        let running = Task { await c.submitSearch("slow") }
        try await waitUntilArrived(search, "slow")
        await c.clearSearch()
        await search.release()
        await running.value

        XCTAssertFalse(c.isSearching, "a cleared search came back when the request landed")
        XCTAssertEqual(c.list.rows.map(\.id), mailboxRows)
    }

    func testPickingAMailboxSupersedesASearchStillOnTheWire() async throws {
        let s = try await store()
        let search = SlowSearch()
        await search.configure(query: "slow", held: true, result: ["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        let mailboxRows = c.list.rows.map(\.id)

        let running = Task { await c.submitSearch("slow") }
        try await waitUntilArrived(search, "slow")
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        await search.release()
        await running.value

        XCTAssertFalse(c.isSearching, "the mailbox the user picked was replaced by a stale search")
        XCTAssertEqual(c.list.rows.map(\.id), mailboxRows)
    }

    func testSelectingTheOutboxAlsoLeavesSearchMode() async throws {
        // The outbox arm `return`s before the search reset, so selecting Outbox left `isSearching`
        // true. `RootView` renders `OutboxListView` whenever the selection is `.outbox`, so from then
        // on every keystroke built results that were never shown — and Enter did the Gmail round trip
        // and the ingest for nothing (review Minor 3).
        let s = try await store()
        let search = FakeSearch()
        await search.setResult(["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        await c.submitSearch("invoice")
        XCTAssertTrue(c.isSearching, "precondition")

        await c.select(item: .outbox)

        XCTAssertFalse(c.isSearching, "search stayed on behind a pane that cannot show it")
    }

    func testStartAlwaysSelectsAMailboxSoTheEmptyArmStaysUnreachable() async throws {
        // Review Minor 4 claimed `clearSearch` could strand results on screen when `selection == nil`.
        // Checked, and it cannot: All Mail is shown UNCONDITIONALLY (GRE-180 — it is the absence of a
        // folder, not a Gmail label, so it cannot be gated on which labels synced), so `start()` always
        // has something to select even in a store with no labels at all.
        //
        // `reloadList()` keeps an `else { list.setRows([]) }` anyway — and it is NOT dead code, which
        // was my error. `RootView` mounts `start()` and the `SyncScheduler` as two concurrent `.task`s,
        // and the scheduler fires `syncNow()` immediately on becoming active, so `reloadList()` can run
        // with `selection` still nil in the window before `start()` has selected anything. Harmless
        // there — the list is empty and `start()`'s own load follows — but benignly reachable, not
        // unreachable.
        //
        // Note which assertion carries the warning: if All Mail ever became conditional a CATEGORY
        // would be selected instead, so `XCTAssertNotNil` would still pass. `XCTAssertEqual(.allMail)`
        // is the line that would fail.
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "Invoice",
                                            internalDate: Date(timeIntervalSince1970: 100))])
        let c = MailboxCoordinator(store: s, search: FakeSearch())

        await c.start()

        XCTAssertNotNil(c.selection, "start() left nothing selected; reloadList's nil arm is now live")
        XCTAssertEqual(c.selection, .allMail)
    }

    func testSwitchingMailboxLeavesSearchMode() async throws {
        let s = try await store()
        let search = FakeSearch()
        await search.setResult(["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        await c.submitSearch("invoice")
        XCTAssertTrue(c.isSearching)

        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))

        XCTAssertFalse(c.isSearching, "picking a mailbox is an exit from search")
    }

    // MARK: - search in both list modes (GRE-448 §8.1)

    func testMessageModeListsTheMatchedMessagesNotTheirConversations() async throws {
        // Fails if message mode collapses the matches: the row would be `.thread("t1")`.
        let s = try await store()
        try await s.upsertMessages([Message(id: "m1b", threadId: "t1", sender: "e@f.com", subject: "Re: Invoice",
                                            internalDate: Date(timeIntervalSince1970: 150))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1b", labelId: "INBOX")])
        let search = FakeSearch()
        await search.setResult(["m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        await c.setListMode(.messages)

        await c.submitSearch("invoice")

        XCTAssertEqual(c.list.rows.map(\.id), [.message("m1")], "m1b shares the thread but did not match")
    }

    func testAResultsReloadStartedBeforeAModeSwitchDoesNotAssignItsRows() async throws {
        // A sync or triage reloads the results, and the list switches to messages while that reload is
        // still building. Fails without the mode check in `loadSearchResults`: the conversation rows it
        // built land on a list that is now in message mode (final review, M1).
        let s = try await store()
        let model = MailListModel(store: s)
        let loading = Task {
            await model.loadSearchResults(messages: [MessageRef(accountId: Account.migratedID, id: "m1")],
                                          accounts: [Account.migratedID])
        }
        await Task.yield()   // the reload runs until its first store read and waits there
        model.mode = .messages

        await loading.value

        XCTAssertTrue(model.rows.isEmpty, "rows built for conversations were assigned in message mode")
    }

    /// Answers, and queues a flip of the list's mode to messages, with none of the reloads a real switch
    /// does. The flip runs at the first store read of the coordinator's row build, so the rows are built
    /// for conversations and finish after it.
    @MainActor final class ListFlippingSearch: Searching {
        weak var list: MailListModel?
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            Task { @MainActor [list] in list?.mode = .messages }
            return SearchOutcome(messages: [MessageRef(accountId: Account.migratedID, id: "m1")])
        }
    }

    func testRowsBuiltBeforeAModeFlipAreDroppedButTheSearchIsKept() async throws {
        // Isolates `runSearch` from the switch's own reload. Fails if the conversation rows it built are
        // assigned to a list now in message mode, or if the search is dropped with them: the next reload
        // would then rebuild the mailbox instead of this query (final review, M1).
        let s = try await store()
        let search = ListFlippingSearch()
        let c = MailboxCoordinator(store: s, search: search)
        search.list = c.list
        await c.start()

        await c.submitSearch("invoice")

        XCTAssertNotEqual(c.list.rows.map(\.id), [.thread("t1")], "conversation rows landed in message mode")
        XCTAssertTrue(c.isSearching, "the search was dropped along with its rows")
        await c.refresh()
        XCTAssertEqual(c.list.rows.map(\.id), [.message("m1")], "a reload did not rebuild this query")
    }

    /// Answers with `result` and, when `switchesMode` is set, starts a real `setListMode(.messages)`. The
    /// switch runs at the first store read of the coordinator's row build, so it lands mid-search.
    @MainActor final class ModeSwitchingSearch: Searching {
        weak var coordinator: MailboxCoordinator?
        var result: [String] = []
        var switchesMode = false
        private(set) var switching: Task<Void, Never>?
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            if switchesMode, let c = coordinator {
                switching = Task { await c.setListMode(.messages) }
            }
            return SearchOutcome(messages: result.map { MessageRef(accountId: Account.migratedID, id: $0) })
        }
    }

    func testAFirstSearchDuringAModeSwitchShowsItsResultsInTheNewMode() async throws {
        // Fails if the search is dropped when the mode changes under it: the switch's reload then finds
        // no search and shows the mailbox, and so does every reload after it (final review, M1).
        let s = try await store()
        let search = ModeSwitchingSearch()
        let c = MailboxCoordinator(store: s, search: search)
        search.coordinator = c
        await c.start()
        search.result = ["m1"]
        search.switchesMode = true

        await c.submitSearch("invoice")
        await search.switching?.value

        XCTAssertEqual(c.listMode, .messages, "precondition: the switch ran")
        XCTAssertTrue(c.isSearching)
        XCTAssertEqual(c.list.rows.map(\.id), [.message("m1")])
        await c.refresh()
        XCTAssertEqual(c.list.rows.map(\.id), [.message("m1")], "a reload rebuilt something else")
    }

    func testASecondSearchDuringAModeSwitchReplacesTheFirstSearchsResults() async throws {
        // Fails if the second search is dropped when the mode changes under it: the switch's reload, and
        // every reload after it, rebuild the FIRST query's matches under the second query.
        let s = try await store()
        let search = ModeSwitchingSearch()
        let c = MailboxCoordinator(store: s, search: search)
        search.coordinator = c
        await c.start()
        search.result = ["m1"]
        await c.submitSearch("invoice")
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")], "precondition: the first search is showing")
        search.result = ["m2"]
        search.switchesMode = true

        await c.submitSearch("lunch")
        await search.switching?.value

        XCTAssertEqual(c.listMode, .messages, "precondition: the switch ran")
        XCTAssertTrue(c.isSearching)
        XCTAssertEqual(c.list.rows.map(\.id), [.message("m2")])
        await c.refresh()
        XCTAssertEqual(c.list.rows.map(\.id), [.message("m2")], "a reload rebuilt the first query")
    }

    /// GRE-487, made deterministic. This is the CI flake that eight consecutive local full runs could
    /// not reproduce.
    ///
    /// The window was between `runSearch` capturing `list.mode` and its assignment of
    /// `searchResultMessages`, which sat below the row build's `await`. A mode switch landing in
    /// there does its own reload, reads the PREVIOUS query's ids, and renders them under the new
    /// query — and then `runSearch` declines to correct it, because its mode guard returns whenever
    /// the switch has moved the mode underneath. Which a mode switch always has.
    ///
    /// The seam puts the switch exactly there rather than hoping the scheduler does.
    func testAModeSwitchLandingInsideTheRowBuildDoesNotResurrectThePreviousQuery() async throws {
        let s = try await store()
        let search = FakeSearch()
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()

        await search.setResult(["m1"])
        await c.submitSearch("invoice")
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t1")], "precondition: the first search is showing")

        await search.setResult(["m2"])
        // Exactly where the reload used to land.
        c.beforeSearchRowsBuild = { [weak c] in await c?.setListMode(.messages) }

        await c.submitSearch("lunch")

        XCTAssertEqual(c.listMode, .messages, "precondition: the switch ran")
        XCTAssertTrue(c.isSearching)
        XCTAssertEqual(c.list.rows.map(\.id), [.message("m2")],
                       "the switch's reload rebuilt the FIRST query's matches under the second query")
    }

    func testSwitchingModeMidSearchReDerivesTheRowsWithoutSearchingAgain() async throws {
        // Fails if the coordinator stores collapsed thread ids (message rows could not be rebuilt), or
        // runs the search again on a mode switch.
        let s = try await store()
        let search = FakeSearch()
        await search.setResult(["m2", "m1"])
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()
        await c.submitSearch("mail")
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t2"), .thread("t1")], "precondition")

        await c.setListMode(.messages)

        XCTAssertTrue(c.isSearching)
        XCTAssertEqual(c.list.rows.map(\.id), [.message("m2"), .message("m1")])
        let calls = await search.calls
        XCTAssertEqual(calls.count, 1, "the stored message ids are re-derived, not searched again")
    }

    // MARK: - GRE-438: holding Return must not fire N Gmail queries

    /// The generation guard discards a superseded search's RESULTS, but every one of them had already
    /// gone to Gmail. Holding Return on a search field therefore fired one query per repeat, each of
    /// which cost quota and was then thrown away.
    @MainActor
    func testRepeatingTheSameQueryWhileOneIsInFlightFiresOneGmailCall() async throws {
        let s = try await store()
        let search = GatedSearch()
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()

        // Every submit runs in its own Task. Awaiting a repeat directly would BLOCK here when the
        // coalescing is absent, hanging the suite instead of failing it.
        let first = Task { await c.submitSearch("invoice") }
        let started = await search.waitUntilCalled(count: 1)
        XCTAssertTrue(started, "the first search never started")
        let repeats = (0..<2).map { _ in Task { await c.submitSearch("invoice") } }
        // Give the repeats a chance to reach Gmail if nothing stops them.
        _ = await search.waitUntilCalled(count: 2)
        await search.release()
        await first.value
        for r in repeats { await r.value }

        let calls = await search.calls
        XCTAssertEqual(calls, ["invoice"], "the repeats are coalesced into the query already running")
    }

    /// Only an IDENTICAL query coalesces. Refining the search while the previous one is still running
    /// must still reach Gmail, or typing a better query would silently do nothing.
    @MainActor
    func testADifferentQueryStillRunsWhileOneIsInFlight() async throws {
        let s = try await store()
        let search = GatedSearch()
        let c = MailboxCoordinator(store: s, search: search)
        await c.start()

        let first = Task { await c.submitSearch("invoice") }
        let started = await search.waitUntilCalled(count: 1)
        XCTAssertTrue(started, "the first search never started")
        let second = Task { await c.submitSearch("receipt") }
        _ = await search.waitUntilCalled(count: 2)
        await search.release()
        await first.value
        await second.value

        let calls = await search.calls
        XCTAssertEqual(calls, ["invoice", "receipt"], "a refined query is not a repeat")
    }
}

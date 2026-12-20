import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-577: Block and Unblock from the coordinator, against a recording filters fake and two accounts.
/// Account A holds a colliding message id "m1" from the same sender, and must never be read or written.
@MainActor
final class BlockSenderTests: XCTestCase {
    let a = Account.migratedID, b = "second"
    let zed = "zed@spam.com"

    actor Filters: FilterManaging {
        struct Refused: Error, LocalizedError { var errorDescription: String? { "Gmail said no" } }
        enum ListMode { case answer, fail, cancel }
        var listed: [String: [MailFilterSpec]]
        let failCreate: Bool
        var listMode: ListMode = .answer
        var failDeleteIDs: Set<String> = []
        private var gated = false
        private let gate = SettlingGate()
        func setListMode(_ m: ListMode) { listMode = m }
        func failDeletes(_ ids: Set<String>) { failDeleteIDs = ids }
        func setListed(_ l: [MailFilterSpec], for acct: String) { listed[acct] = l }
        /// The next list waits for `release()`.
        func gateNextList() { gated = true }
        func release() async { await gate.release() }
        private(set) var lists: [String] = []
        private(set) var creates: [(spec: MailFilterSpec, accountId: String)] = []
        private(set) var deletes: [(id: String, accountId: String)] = []
        private var next = 0
        init(_ listed: [String: [MailFilterSpec]] = [:], failCreate: Bool = false) {
            self.listed = listed; self.failCreate = failCreate
        }
        func list(accountId: String) async throws -> [MailFilterSpec] {
            lists.append(accountId)
            // The answer is taken BEFORE the gate, as Gmail answers at the moment it is asked: a write
            // made while this call waits is not in what it returns.
            let answer = listed[accountId] ?? []
            if gated { gated = false; await gate.wait() }
            switch listMode {
            case .fail: throw Refused()
            case .cancel: throw CancellationError()
            case .answer: return answer
            }
        }
        func create(_ filter: MailFilterSpec, accountId: String) async throws {
            if failCreate { throw Refused() }
            creates.append((filter, accountId))
            next += 1
            var stored = filter
            stored.id = "new\(next)"
            listed[accountId, default: []].append(stored)
        }
        func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws {}
        func delete(id: String, accountId: String) async throws {
            if failDeleteIDs.contains(id) { throw Refused() }
            deletes.append((id, accountId))
            listed[accountId]?.removeAll { $0.id == id }
        }
    }

    /// Answers like a hybrid `from:` search whose local half is loose: every message of B, whoever sent it.
    struct LooseSearch: Searching {
        let hits: [MessageRef]
        let truncatedAt: Int?
        var failures: [AccountSyncFailure] = []
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            SearchOutcome(messages: hits.filter { accounts.contains($0.accountId) }, truncatedAt: truncatedAt,
                          failures: failures)
        }
    }

    /// A clock the test moves.
    final class Clock: @unchecked Sendable {
        var date = Date(timeIntervalSince1970: 1_000_000)
        func advance(_ seconds: TimeInterval) { date = date.addingTimeInterval(seconds) }
    }

    /// Gmail refusing every queued change for good, as `MutationFlusher` reports it.
    struct RefusingFlush: MutationFlushing {
        func flush() async -> FlushOutcome {
            FlushOutcome(reverted: [RevertedChange(kind: .trash, added: ["TRASH"], removed: ["INBOX"])])
        }
    }

    func fixture() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@example.com", sortIndex: 0, setupCompletedAt: Date()))
        try await s.upsertAccount(Account(id: b, email: "b@example.com", sortIndex: 1, setupCompletedAt: Date()))
        var labels: [Label] = []
        for acct in [a, b] {
            for id in ["INBOX", "UNREAD", "TRASH", "SPAM"] {
                labels.append(Label(id: id, name: id, type: "system", accountId: acct))
            }
        }
        try await s.upsertLabels(labels)
        func add(_ id: String, _ sender: String, _ acct: String, _ label: String) async throws {
            try await s.upsertThreads([Thread(id: "t-\(id)", accountId: acct)])
            try await s.upsertMessages([Message(id: id, threadId: "t-\(id)", sender: sender, subject: "S",
                                                internalDate: Date(timeIntervalSince1970: 1), accountId: acct)])
            try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: label, accountId: acct)])
        }
        try await add("m1", "Zed <Zed@Spam.com>", b, "INBOX")
        try await add("m2", "Zed <zed@spam.com>", b, "TRASH")       // left in the Trash
        try await add("m3", "zed@spam.com", b, "SPAM")              // left in Spam, already out of the Inbox
        try await add("m4", "Jim <xzed@spam.com>", b, "INBOX")      // a looser match, another sender
        try await add("m5", "Boss <boss@work.com>", b, "INBOX")
        try await add("m1", "Zed <zed@spam.com>", a, "INBOX")       // A's colliding id, same sender
        return s
    }

    func coordinator(_ s: MailStore, _ filters: Filters, truncatedAt: Int? = nil,
                     searchFailures: [AccountSyncFailure] = [], flush: any MutationFlushing = NoFlush(),
                     clock: Clock = Clock()) async -> MailboxCoordinator {
        let hits = ["m1", "m2", "m3", "m4", "m5"].map { MessageRef(accountId: b, id: $0) }
            + [MessageRef(accountId: a, id: "m1")]
        let c = MailboxCoordinator(store: s, flush: flush,
                                   search: LooseSearch(hits: hits, truncatedAt: truncatedAt, failures: searchFailures),
                                   filters: filters, scopeDefaults: .transient(), now: { clock.date })
        await c.start()
        return c
    }

    func assertAUntouched(_ s: MailStore, _ f: Filters, file: StaticString = #filePath, line: UInt = #line) async throws {
        let queued = try await s.pendingMutations(accountId: a)
        XCTAssertTrue(queued.isEmpty, "a mutation was queued for A", file: file, line: line)
        let lists = await f.lists, creates = await f.creates, deletes = await f.deletes
        XCTAssertFalse(lists.contains(a), "A's filters were read", file: file, line: line)
        XCTAssertFalse(creates.contains { $0.accountId == a || $0.spec.accountId == a }, file: file, line: line)
        XCTAssertFalse(deletes.contains { $0.accountId == a }, file: file, line: line)
    }

    // MARK: - The caption

    func testTheActionReadsBlockThenUnblockOnceBlocked() async throws {
        let s = try await fixture(), f = Filters()
        let c = await coordinator(s, f)
        XCTAssertEqual(c.blockAction(senderAddress: "Zed@Spam.com", accountId: b, isSent: false, isDraft: false),
                       .block(address: zed, accountId: b))
        XCTAssertEqual(BlockSenderAction.block(address: zed, accountId: b).title, "Block \"zed@spam.com\"…")
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: false)
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .unblock(address: zed, accountId: b))
        XCTAssertEqual(BlockSenderAction.unblock(address: zed, accountId: b).title, "Unblock \"zed@spam.com\"")
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: a, isSent: false, isDraft: false),
                       .block(address: zed, accountId: a), "blocked in B only")
    }

    func testNotOfferedOnOwnMailDraftsOwnAddressesOrUnsafeAddresses() async throws {
        let c = await coordinator(try await fixture(), Filters())
        XCTAssertNil(c.blockAction(senderAddress: zed, accountId: b, isSent: true, isDraft: false))
        XCTAssertNil(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: true))
        XCTAssertNil(c.blockAction(senderAddress: "", accountId: b, isSent: false, isDraft: false))
        XCTAssertNil(c.blockAction(senderAddress: "B@example.com", accountId: b, isSent: false, isDraft: false))
        XCTAssertNil(c.blockAction(senderAddress: "a@example.com", accountId: b, isSent: false, isDraft: false),
                     "another of the user's own accounts")
        XCTAssertNil(c.blockAction(senderAddress: "a@b.com OR c@d.com", accountId: b, isSent: false, isDraft: false))
    }

    func testTheCachedSetLoadsFromGmailsFilters() async throws {
        let f = Filters([b: [MailFilterSpec(accountId: b, id: "x", from: zed, addLabelIds: ["TRASH"])]])
        let c = await coordinator(try await fixture(), f)
        await c.refreshBlockedSenders(accountIds: [b])
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .unblock(address: zed, accountId: b))
        await c.refreshBlockedSenders(accountIds: [b])
        let lists = await f.lists
        XCTAssertEqual(lists, [b], "fresh within five minutes: not listed again")
    }

    // MARK: - Block

    func testBlockAsksFirstAndTheRequestTakesTheKeyboard() async throws {
        let f = Filters()
        let c = await coordinator(try await fixture(), f)
        XCTAssertFalse(c.isModalPresented, "nothing else up in this fixture")
        await c.perform(.block(address: zed, accountId: b))
        XCTAssertEqual(c.blockPending, BlockRequest(address: zed, accountId: b))
        XCTAssertTrue(c.isModalPresented)
        let creates = await f.creates
        XCTAssertTrue(creates.isEmpty, "nothing is written before the confirmation")
        c.cancelBlock()
        XCTAssertNil(c.blockPending)
        XCTAssertFalse(c.isModalPresented)
    }

    func testConfirmCreatesExactlyOneBlockFilterOnTheMessagesAccount() async throws {
        let s = try await fixture(), f = Filters()
        let c = await coordinator(s, f)
        await c.perform(.block(address: zed, accountId: b))
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: false)
        XCTAssertNil(c.blockPending)
        let creates = await f.creates
        XCTAssertEqual(creates.count, 1)
        XCTAssertEqual(creates.first?.accountId, b)
        XCTAssertEqual(creates.first?.spec, BlockFilter.spec(blocking: zed, accountId: b))
        XCTAssertEqual(c.statusMessage, "Blocked zed@spam.com.")
        let queued = try await s.pendingMutations(accountId: b)
        XCTAssertTrue(queued.isEmpty, "existing mail is left where it is")
        try await assertAUntouched(s, f)
    }

    /// "Blocked x." stays as long as an error line, not the 1.2 s of a triage line, which flashed past
    /// unread (founder, 2026-11-09). With short clocks: still showing well after the triage time.
    func testTheBlockedLineStaysAsLongAsAnErrorLine() async throws {
        let c = MailboxCoordinator(store: try await fixture(), flush: NoFlush(),
                                   search: LooseSearch(hits: [], truncatedAt: nil, failures: []),
                                   filters: Filters(), statusDuration: .milliseconds(30),
                                   revertStatusDuration: .milliseconds(1500), scopeDefaults: .transient())
        await c.start()
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: false)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(c.statusMessage, "Blocked zed@spam.com.", "still showing ten triage-lengths later")
        await c.perform(.unblock(address: zed, accountId: b))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(c.statusMessage, "Unblocked zed@spam.com.")
    }

    func testABlockAlreadyInGmailIsNotCreatedTwice() async throws {
        let f = Filters([b: [MailFilterSpec(accountId: b, id: "x", from: "ZED@spam.com",
                                            addLabelIds: ["TRASH"])]])
        let c = await coordinator(try await fixture(), f)
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: false)
        let creates = await f.creates
        XCTAssertTrue(creates.isEmpty)
        XCTAssertEqual(c.statusMessage, "Blocked zed@spam.com.")
    }

    func testMovingExistingMailTrashesOnlyThatSendersMailInThatAccount() async throws {
        let s = try await fixture(), f = Filters()
        let c = await coordinator(s, f)
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: true)
        let queued = try await s.pendingMutations(accountId: b)
        XCTAssertEqual(queued.map(\.messageId), ["m1"], "not the Trash, not Spam, not xzed@, not boss@")
        XCTAssertEqual(queued.first?.operation, "trash", "the app's own Move to Trash, not a label edit")
        let m1 = try await s.labelIDs(forMessage: "m1", accountId: b)
        XCTAssertEqual(m1, ["TRASH"])
        let m2 = try await s.labelIDs(forMessage: "m2", accountId: b)
        XCTAssertEqual(m2, ["TRASH"])
        XCTAssertEqual(c.statusMessage, "Blocked zed@spam.com. Moved 1 message to Trash.")
        try await assertAUntouched(s, f)
        let aLabels = try await s.labelIDs(forMessage: "m1", accountId: a)
        XCTAssertEqual(aLabels, ["INBOX"])
    }

    func testTheMoveIsUndoableButTheBlockStays() async throws {
        let s = try await fixture(), f = Filters()
        let c = await coordinator(s, f)
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: true)
        await c.undo()
        let m1 = try await s.labelIDs(forMessage: "m1", accountId: b)
        XCTAssertEqual(m1, ["INBOX"])
        let deletes = await f.deletes
        XCTAssertTrue(deletes.isEmpty, "undo puts the mail back; Unblock is what removes the filter")
    }

    func testATruncatedSearchSaysOlderMailWasNotMoved() async throws {
        let s = try await fixture()
        let c = await coordinator(s, Filters(), truncatedAt: 200)
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: true)
        XCTAssertEqual(c.statusMessage,
                       "Blocked zed@spam.com. Moved 1 message to Trash. Older mail from them was not moved.")
    }

    func testAFailedBlockMovesNothingAndSaysSo() async throws {
        let s = try await fixture(), f = Filters(failCreate: true)
        let c = await coordinator(s, f)
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: true)
        let queued = try await s.pendingMutations(accountId: b)
        XCTAssertTrue(queued.isEmpty)
        XCTAssertEqual(c.statusMessage, "Couldn't block zed@spam.com: Gmail said no")
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .block(address: zed, accountId: b))
    }

    // MARK: - Unblock

    func testUnblockDeletesOnlyExactBlocksOfThatAddress() async throws {
        let block = MailFilterSpec(accountId: b, id: "blk", from: zed, addLabelIds: ["TRASH"])
        let dupe = MailFilterSpec(accountId: b, id: "dup", from: "Zed@Spam.com", addLabelIds: ["TRASH"])
        let near = MailFilterSpec(accountId: b, id: "near", from: zed, subject: "x",
                                  addLabelIds: ["TRASH"])
        let other = MailFilterSpec(accountId: b, id: "other", from: "boss@work.com",
                                   addLabelIds: ["TRASH"])
        let mine = MailFilterSpec(accountId: b, id: "mine", from: zed, addLabelIds: ["STARRED"])
        let s = try await fixture()
        let f = Filters([b: [block, near, other, dupe, mine]])
        let c = await coordinator(s, f)
        await c.perform(.unblock(address: zed, accountId: b))
        XCTAssertNil(c.blockPending, "Unblock does not ask")
        let deletes = await f.deletes
        XCTAssertEqual(deletes.map(\.id), ["blk", "dup"])
        XCTAssertTrue(deletes.allSatisfy { $0.accountId == b })
        XCTAssertEqual(c.statusMessage, "Unblocked zed@spam.com.")
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .block(address: zed, accountId: b))
        try await assertAUntouched(s, f)
    }

    func testUnblockingWhatIsNoLongerBlockedSaysSo() async throws {
        let f = Filters()
        let c = await coordinator(try await fixture(), f)
        await c.perform(.unblock(address: zed, accountId: b))
        let deletes = await f.deletes
        XCTAssertTrue(deletes.isEmpty)
        XCTAssertEqual(c.statusMessage, "zed@spam.com isn't blocked.")
    }

    // MARK: - Review wave (I1, I3, M4, M5, M6, M9)

    func testACancelledReadLeavesTheAccountDue() async throws {
        let f = Filters([b: [BlockFilter.spec(blocking: zed, accountId: b)]])
        await f.setListMode(.cancel)
        let c = await coordinator(try await fixture(), f)
        await c.refreshBlockedSenders(accountIds: [b])
        await f.setListMode(.answer)
        await c.refreshBlockedSenders(accountIds: [b])
        let lists = await f.lists
        XCTAssertEqual(lists, [b, b], "a cancelled read stamps nothing, so the next refresh reads again")
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .unblock(address: zed, accountId: b))
    }

    /// The view's `.task(id:)` is cancelled on every conversation change; the read it started must
    /// still land.
    func testCancellingTheCallerDoesNotCancelTheRead() async throws {
        let f = Filters([b: [BlockFilter.spec(blocking: zed, accountId: b)]])
        let c = await coordinator(try await fixture(), f)
        await f.gateNextList()
        let caller = Task { await c.refreshBlockedSenders(accountIds: [b]) }
        while await f.lists.isEmpty { await Task.yield() }
        caller.cancel()
        await f.release()
        await caller.value
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .unblock(address: zed, accountId: b))
    }

    func testAFailedReadRetriesAfterThirtySecondsNotFiveMinutes() async throws {
        let f = Filters([b: [BlockFilter.spec(blocking: zed, accountId: b)]])
        await f.setListMode(.fail)
        let clock = Clock()
        let c = await coordinator(try await fixture(), f, clock: clock)
        await c.refreshBlockedSenders(accountIds: [b])
        await f.setListMode(.answer)
        clock.advance(29)
        await c.refreshBlockedSenders(accountIds: [b])
        var lists = await f.lists
        XCTAssertEqual(lists.count, 1, "not yet")
        clock.advance(2)
        await c.refreshBlockedSenders(accountIds: [b])
        lists = await f.lists
        XCTAssertEqual(lists.count, 2, "retried after the short window")
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .unblock(address: zed, accountId: b))
    }

    func testAGoodReadIsFreshForFiveMinutesThenReadAgain() async throws {
        let f = Filters()
        let clock = Clock()
        let c = await coordinator(try await fixture(), f, clock: clock)
        await c.refreshBlockedSenders(accountIds: [b])
        clock.advance(299)
        await c.refreshBlockedSenders(accountIds: [b])
        var lists = await f.lists
        XCTAssertEqual(lists.count, 1)
        await f.setListed([BlockFilter.spec(blocking: zed, accountId: b)], for: b)
        clock.advance(2)
        await c.refreshBlockedSenders(accountIds: [b])
        lists = await f.lists
        XCTAssertEqual(lists.count, 2)
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .unblock(address: zed, accountId: b))
    }

    /// A read that started before a Block cannot land after it and bring the Block caption back.
    func testAReadInFlightDuringABlockIsDiscarded() async throws {
        let f = Filters()
        let c = await coordinator(try await fixture(), f)
        await f.gateNextList()
        let refresh = Task { await c.refreshBlockedSenders(accountIds: [b]) }
        while await f.lists.isEmpty { await Task.yield() }
        // The gated list already captured "no filters"; the block lands while it waits.
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: false)
        await f.release()
        await refresh.value
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .unblock(address: zed, accountId: b))
    }

    func testSettingsChangesMakeTheMailboxReadAgain() async throws {
        let f = Filters([b: [BlockFilter.spec(blocking: zed, accountId: b)]])
        let c = await coordinator(try await fixture(), f)
        await c.refreshBlockedSenders(accountIds: [b])
        await f.setListed([], for: b)    // unblocked in Settings
        await c.filtersChanged(accountId: b)
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .block(address: zed, accountId: b))
    }

    func testARefusedMoveStillSaysTheBlockHappened() async throws {
        let s = try await fixture(), f = Filters()
        let c = await coordinator(s, f, flush: RefusingFlush())
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: true)
        XCTAssertEqual(c.statusMessage, "Blocked zed@spam.com. Couldn't move all existing mail to Trash.")
        let creates = await f.creates
        XCTAssertEqual(creates.count, 1)
    }

    func testAnUnreachableGmailSearchIsSaid() async throws {
        let s = try await fixture()
        let c = await coordinator(s, Filters(), searchFailures: [AccountSyncFailure(accountId: b, email: nil, message: "offline")])
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: true)
        XCTAssertEqual(c.statusMessage,
                       "Blocked zed@spam.com. Moved 1 message to Trash. Couldn't search Gmail for older mail.")
    }

    /// Threaded mode: the open conversation's only Inbox message goes to Trash, so the pane moves on,
    /// as Move to Trash does.
    func testMovingTheOpenConversationsMailAdvancesThePane() async throws {
        let s = try await fixture()
        let c = await coordinator(s, Filters())
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        let open = MailTarget.thread(account: b, id: "t-m1")
        XCTAssertTrue(c.list.rows.contains { $0.id == open })
        c.selectFromList([open])
        await c.loadOpened(open)
        await c.confirmBlock(BlockRequest(address: zed, accountId: b), moveExisting: true)
        XCTAssertFalse(c.list.rows.contains { $0.id == open }, "left the Inbox")
        XCTAssertEqual(c.selectedTargets.count, 1, "the next row is open")
        XCTAssertFalse(c.selectedTargets.contains(open))
        XCTAssertFalse(c.reading.messages.isEmpty, "and showing")
        XCTAssertFalse(c.reading.messages.contains { $0.id == "m1" && $0.accountId == b })
    }

    func testUnblockWithOneCopyRefusedSaysTheBlockRemains() async throws {
        let one = MailFilterSpec(accountId: b, id: "one", from: zed, addLabelIds: ["TRASH"])
        let two = MailFilterSpec(accountId: b, id: "two", from: zed, addLabelIds: ["TRASH"])
        let f = Filters([b: [one, two]])
        await f.failDeletes(["two"])
        let c = await coordinator(try await fixture(), f)
        await c.perform(.unblock(address: zed, accountId: b))
        let deletes = await f.deletes
        XCTAssertEqual(deletes.map(\.id), ["one"])
        XCTAssertEqual(c.statusMessage, "Couldn't fully unblock zed@spam.com: one copy of the block remains in Gmail.")
        XCTAssertEqual(c.blockAction(senderAddress: zed, accountId: b, isSent: false, isDraft: false),
                       .unblock(address: zed, accountId: b), "still blocked by the copy that remains")
    }

    func testUnblockWithEveryCopyRefused() async throws {
        let f = Filters([b: [BlockFilter.spec(blocking: zed, accountId: b)].map { var x = $0; x.id = "one"; return x }])
        await f.failDeletes(["one"])
        let c = await coordinator(try await fixture(), f)
        await c.perform(.unblock(address: zed, accountId: b))
        XCTAssertEqual(c.statusMessage, "Couldn't unblock zed@spam.com: Gmail said no")
    }
}

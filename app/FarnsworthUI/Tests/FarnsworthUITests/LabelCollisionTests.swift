import XCTest
@testable import FarnsworthUI
import MailStore

/// Two accounts holding DIFFERENT user labels under the SAME Gmail id.
///
/// Gmail assigns user-label ids per mailbox (`Label_1`, `Label_3`, ...), so this is the ordinary case
/// with two accounts, not a malformed one. The fixture is shaped like the defect (CLAUDE.md, "a fixture
/// matching the DEFAULT cannot see the parameter"): both accounts in scope at once, the same id on both
/// sides, and the mail of each carrying its own account's label.
///
/// - primary (`personal@example.com`): `Label_3` = "Travel"; `Label_7` = "Work".
/// - second (`work@example.com`): `Label_3` = "Receipts"; `Label_9` = "Work" (same NAME, different id).
///
/// Mail:
/// - `tA`/`mA`: primary, INBOX + UNREAD + primary's `Label_3` (Travel).
/// - `tB1`/`mB1`, `tB2`/`mB2`: second, INBOX + UNREAD + second's `Label_3` (Receipts).
/// - `tA2`/`mA2`: primary, INBOX only, no user label (a target to drop labels onto).
/// - `tB3`/`mB3`: second, INBOX only, no user label.
///
/// Message and thread ids never collide across the two accounts on purpose: this suite is about LABEL
/// ids. A colliding message/thread id is covered separately, by `CollidingTargetTests` (the bare-id
/// scoping slice's headline fixture; `accountId(forMessage:)`, the old lowest-account guess, is gone).
@MainActor
final class LabelCollisionTests: XCTestCase {
    static let second = "second"
    let travel = UserLabel(account: Account.migratedID, labelID: "Label_3", name: "Travel")
    let receipts = UserLabel(account: LabelCollisionTests.second, labelID: "Label_3", name: "Receipts")

    private func fixture() async throws -> MailStore {
        let s = try MailStore()
        let a = Account.migratedID, b = Self.second
        try await s.upsertAccount(Account(id: a, email: "personal@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "work@example.com", sortIndex: 1))
        var labels: [Label] = []
        for acct in [a, b] {
            labels += [Label(id: "INBOX", name: "INBOX", type: "system", accountId: acct),
                       Label(id: "UNREAD", name: "UNREAD", type: "system", accountId: acct),
                       Label(id: "STARRED", name: "STARRED", type: "system", accountId: acct)]
        }
        labels += [
            Label(id: "Label_3", name: "Travel", type: "user", bgColor: "#111111", accountId: a),
            Label(id: "Label_7", name: "Work", type: "user", accountId: a),
            Label(id: "Label_3", name: "Receipts", type: "user", bgColor: "#222222", accountId: b),
            Label(id: "Label_9", name: "Work", type: "user", accountId: b),
        ]
        try await s.upsertLabels(labels)
        try await s.upsertThreads([Thread(id: "tA", accountId: a), Thread(id: "tA2", accountId: a),
                                   Thread(id: "tB1", accountId: b), Thread(id: "tB2", accountId: b),
                                   Thread(id: "tB3", accountId: b)])
        try await s.upsertMessages([
            Message(id: "mA", threadId: "tA", subject: "A trip", internalDate: Date(timeIntervalSince1970: 1), accountId: a),
            Message(id: "mA2", threadId: "tA2", subject: "A plain", internalDate: Date(timeIntervalSince1970: 2), accountId: a),
            Message(id: "mB1", threadId: "tB1", subject: "B receipt 1", internalDate: Date(timeIntervalSince1970: 3), accountId: b),
            Message(id: "mB2", threadId: "tB2", subject: "B receipt 2", internalDate: Date(timeIntervalSince1970: 4), accountId: b),
            Message(id: "mB3", threadId: "tB3", subject: "B plain", internalDate: Date(timeIntervalSince1970: 5), accountId: b),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "mA", labelId: "INBOX", accountId: a),
            MessageLabel(messageId: "mA", labelId: "UNREAD", accountId: a),
            MessageLabel(messageId: "mA", labelId: "Label_3", accountId: a),
            MessageLabel(messageId: "mA2", labelId: "INBOX", accountId: a),
            MessageLabel(messageId: "mB1", labelId: "INBOX", accountId: b),
            MessageLabel(messageId: "mB1", labelId: "UNREAD", accountId: b),
            MessageLabel(messageId: "mB1", labelId: "Label_3", accountId: b),
            MessageLabel(messageId: "mB2", labelId: "INBOX", accountId: b),
            MessageLabel(messageId: "mB2", labelId: "UNREAD", accountId: b),
            MessageLabel(messageId: "mB2", labelId: "Label_3", accountId: b),
            MessageLabel(messageId: "mB3", labelId: "INBOX", accountId: b),
        ])
        return s
    }

    private func coordinator(_ store: MailStore, search: any Searching = NoSearch(),
                             labels: any LabelManaging = NoLabelManaging()) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: store, search: search, labels: labels, scopeDefaults: .transient())
        await c.start()
        XCTAssertEqual(c.scopedAccounts, [Account.migratedID, Self.second], "fixture must put BOTH accounts in scope")
        return c
    }

    private func userLabels(_ c: MailboxCoordinator) -> [UserLabel] { c.sidebar.userLabels }

    // MARK: sidebar identity

    /// Same id AND same name in both accounts is the case where two value-equal sidebar items would
    /// collapse into one `ForEach` row and one selection tag.
    func testTheSameIdAndNameInTwoAccountsAreTwoSidebarRows() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com"))
        try await s.upsertAccount(Account(id: Self.second, email: "work@example.com", sortIndex: 1))
        try await s.upsertLabels([
            Label(id: "Label_1", name: "Bills", type: "user", accountId: Account.migratedID),
            Label(id: "Label_1", name: "Bills", type: "user", accountId: Self.second),
        ])
        let model = SidebarModel(store: s)
        await model.load(accounts: [Account.migratedID, Self.second])
        let items = model.sections.first { $0.id == "labels" }?.items ?? []
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(Set(items).count, 2, "two accounts' labels must be two distinct sidebar items")
        XCTAssertEqual(Set(model.userLabels.map(\.account)), [Account.migratedID, Self.second])
    }

    // MARK: listing

    func testSelectingAUserLabelListsOnlyItsOwnAccountsMail() async throws {
        let c = await coordinator(try await fixture())
        await c.select(item: .userLabel(receipts))
        XCTAssertEqual(Set(c.list.rows.map(\.threadID)), ["tB1", "tB2"],
                       "another account's mail carrying a same-id label must not be listed")
        await c.select(item: .userLabel(travel))
        XCTAssertEqual(c.list.rows.map(\.threadID), ["tA"])
    }

    func testTheSameListingHoldsWithThreadingOff() async throws {
        let c = await coordinator(try await fixture())
        await c.setListMode(.messages)
        await c.select(item: .userLabel(travel))
        XCTAssertEqual(c.list.rows.map(\.id), [.message("mA")])
    }

    // MARK: badges

    func testAUserLabelsBadgeCountsOnlyItsOwnAccount() async throws {
        let model = SidebarModel(store: try await fixture())
        await model.load(accounts: [Account.migratedID, Self.second])
        XCTAssertEqual(model.unreadCount(for: travel), 1)
        XCTAssertEqual(model.unreadCount(for: receipts), 2)
        // System labels stay unified across accounts: one INBOX badge summing both.
        XCTAssertEqual(model.unread["INBOX"], 3)
    }

    /// Two count loads in flight at once, an older one over BOTH accounts (the launch count, which
    /// `start()` now runs after the window shows) and a newer one over the second account alone (the
    /// user narrowed the scope meanwhile). The older one does more reads, so it finishes LAST; it must
    /// not write, or the sidebar shows the old scope's badges until the next refresh (security review
    /// 2026-11-02).
    func testAnOlderCountLoadFinishingLastDoesNotOverwriteANewerOne() async throws {
        let model = SidebarModel(store: try await fixture())
        let older = Task { await model.loadCounts(accounts: [Account.migratedID, Self.second]) }
        await Task.yield()
        let newer = Task { await model.loadCounts(accounts: [Self.second]) }
        await older.value
        await newer.value
        XCTAssertEqual(model.unread["INBOX"], 2, "the newer scope's count (the second account alone)")
        XCTAssertEqual(model.unreadCount(for: travel), 0, "the narrowed-out account's label has no badge")
    }

    /// GRE-537: Drafts shows its TOTAL draft count, per account in one account's scope and summed under
    /// All Accounts, a trashed draft excluded. Read with the unread counts, under the same newest-load guard.
    func testDraftsCountsEveryDraftPerAccountAndSummed() async throws {
        let s = try await fixture()
        let a = Account.migratedID, b = Self.second
        try await s.upsertLabels([Label(id: "DRAFT", name: "DRAFT", type: "system", accountId: a),
                                  Label(id: "DRAFT", name: "DRAFT", type: "system", accountId: b),
                                  Label(id: "TRASH", name: "TRASH", type: "system", accountId: b)])
        for (acct, id, labels) in [(a, "da", ["DRAFT"]), (b, "db1", ["DRAFT"]), (b, "db2", ["DRAFT"]),
                                   (b, "db3", ["DRAFT", "TRASH"])] {
            try await s.upsertMessages([Message(id: id, threadId: acct == a ? "tA" : "tB1", subject: "S",
                                                internalDate: Date(timeIntervalSince1970: 9), accountId: acct)])
            try await s.upsertMessageLabels(labels.map { MessageLabel(messageId: id, labelId: $0, accountId: acct) })
        }
        let model = SidebarModel(store: s)
        await model.load(accounts: [b])
        XCTAssertEqual(model.draftCount, 2, "the second account's two live drafts; the trashed one does not count")
        await model.load(accounts: [a, b])
        XCTAssertEqual(model.draftCount, 3)
    }

    func testAUserLabelsBadgeCountsOnlyItsOwnAccountWithThreadingOff() async throws {
        let model = SidebarModel(store: try await fixture())
        model.mode = .messages
        await model.load(accounts: [Account.migratedID, Self.second])
        XCTAssertEqual(model.unreadCount(for: travel), 1)
        XCTAssertEqual(model.unreadCount(for: receipts), 2)
        XCTAssertEqual(model.unread["INBOX"], 3)
    }

    func testAUserLabelsColourIsItsOwnAccounts() async throws {
        let model = SidebarModel(store: try await fixture())
        await model.load(accounts: [Account.migratedID, Self.second])
        XCTAssertEqual(model.colour(for: travel), "#111111")
        XCTAssertEqual(model.colour(for: receipts), "#222222")
    }

    // MARK: display

    func testTwoVisibleLabelsWithTheSameNameAreSuffixedWithTheirAddress() async throws {
        let model = SidebarModel(store: try await fixture())
        await model.load(accounts: [Account.migratedID, Self.second])
        let names = model.userLabels.map(\.displayName)
        XCTAssertEqual(Set(names), ["Receipts", "Travel", "Work (personal@example.com)", "Work (work@example.com)"],
                       "only the colliding NAME is suffixed; a colliding id with distinct names is not")
    }

    func testNoSuffixWhenOnlyOneOfTheSameNamedLabelsIsInScope() async throws {
        let model = SidebarModel(store: try await fixture())
        await model.load(accounts: [Self.second])
        XCTAssertEqual(Set(model.userLabels.map(\.displayName)), ["Receipts", "Work"])
    }

    // MARK: chips

    /// Under All Accounts the Inbox lists both accounts' mail. A chip resolved by bare id could name the
    /// OTHER account's label: "Receipts" on a trip, or "Travel" on a receipt.
    func testAListRowNeverShowsAnotherAccountsLabelName() async throws {
        let c = await coordinator(try await fixture())
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        let chips = Dictionary(uniqueKeysWithValues: c.list.rows.map { ($0.threadID, $0.chips.map(\.name)) })
        XCTAssertFalse(chips["tA"]?.contains("Receipts") ?? true, "primary's thread labelled with second's name")
        XCTAssertFalse(chips["tB1"]?.contains("Travel") ?? true, "second's thread labelled with primary's name")
    }

    func testAListRowInOneAccountScopeShowsItsOwnLabel() async throws {
        let c = await coordinator(try await fixture())
        await c.setScope(.account(Self.second))
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        let row = c.list.rows.first { $0.threadID == "tB1" }
        XCTAssertEqual(row?.chips.map(\.name), ["Receipts"])
    }

    func testTheReadingPaneShowsOnlyTheOpenMessagesOwnLabel() async throws {
        let c = await coordinator(try await fixture())
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        await c.select(.thread("tA"))
        XCTAssertEqual(c.reading.labelChips.map(\.name).filter { $0 != "Inbox" }, ["Travel"])
        await c.select(.thread(account: Self.second, id: "tB1"))
        XCTAssertEqual(c.reading.labelChips.map(\.name).filter { $0 != "Inbox" }, ["Receipts"])
    }

    // MARK: search

    private actor RecordingSearch: Searching {
        var accounts: [Set<String>] = []
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            self.accounts.append(accounts)
            return SearchOutcome(messages: [])
        }
    }

    func testSearchingInsideAUserLabelSearchesOnlyItsAccount() async throws {
        let search = RecordingSearch()
        let c = await coordinator(try await fixture(), search: search)
        await c.select(item: .userLabel(receipts))
        c.searchScope = .currentMailbox
        await c.submitSearch("receipt")
        let seen = await search.accounts
        XCTAssertEqual(seen.last, [Self.second], "label:\"Label_3\" in primary is Travel, not Receipts")
    }

    func testSearchingAllMailFromAUserLabelStillSpansTheScope() async throws {
        let search = RecordingSearch()
        let c = await coordinator(try await fixture(), search: search)
        await c.select(item: .userLabel(receipts))
        c.searchScope = .allMail
        await c.submitSearch("receipt")
        let seen = await search.accounts
        XCTAssertEqual(seen.last, [Account.migratedID, Self.second])
    }

    // MARK: applying a label

    /// `messageID` names its own account by the fixture's own convention (see the header comment):
    /// "mA..." lives under primary, "mB..." under second. GRE-205 Task 8 deleted the bare, unqualified
    /// `labelIDs(forMessage:)` this used to call, so the account has to be resolved somehow; every
    /// caller in this file already knows which prefix it is passing.
    private func labels(_ s: MailStore, _ messageID: String) async throws -> Set<String> {
        let accountId = messageID.hasPrefix("mB") ? Self.second : Account.migratedID
        return try await s.labelIDs(forMessage: messageID, accountId: accountId)
    }

    /// The wrong-label write: dropping primary's mail on second's "Receipts" row would have linked
    /// primary's OWN `Label_3`, which is "Travel", because the store derives the account from the
    /// message and the label id is the same.
    func testDroppingMailOnAnotherAccountsLabelWritesNothing() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.applyLabel(.thread("tA2"), label: receipts)
        let after = try await labels(s, "mA2")
        XCTAssertFalse(after.contains("Label_3"), "primary's Travel was applied in place of second's Receipts")
        let queued = try await s.pendingMutations(accountId: Account.migratedID)
        XCTAssertTrue(queued.isEmpty, "nothing may reach Gmail either")
        XCTAssertNotNil(c.statusMessage, "a refused drop must say so")
    }

    /// The label row itself is missing (never written to the `label` table), so the write throws a
    /// foreign-key violation inside `mutate`'s per-target catch (GRE-514): before the fix, `applyLabel`
    /// returned `true` unconditionally once `belong` passed, regardless of whether `mutate` actually
    /// wrote anything, so a ghost label reported success while writing nothing.
    func testApplyingALabelThatCannotBeWrittenIsNotReportedAsApplied() async throws {
        let c = await coordinator(try await fixture())
        let ghost = UserLabel(account: Self.second, labelID: "Label_missing", name: "Ghost")
        let applied = await c.applyLabel([.thread(account: Self.second, id: "tB3")], label: ghost)
        XCTAssertFalse(applied, "no row was written, so it must not report success")
    }

    func testDroppingMailOnItsOwnAccountsLabelApplies() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.applyLabel(.thread(account: Self.second, id: "tB3"), label: receipts)
        let after = try await labels(s, "mB3")
        XCTAssertTrue(after.contains("Label_3"))
    }

    /// Pinned so the store-error tests below can show their message differs from this one.
    func testTheCrossAccountRefusalNamesTheLabelsAccount() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.applyLabel(.thread("tA2"), label: receipts)
        XCTAssertEqual(c.statusMessage,
                       "Receipts is a label in work@example.com. Mail from another account can't carry it.")
    }

    // MARK: a store error is not a cross-account refusal (label-polish item 2)

    /// `belong`'s owner lookup used to swallow a thrown store read with `try?`, turning it into an
    /// EMPTY owner set that then failed the `owners == [label.account]` check below it -- reporting
    /// the mail as belonging to another account, a claim the store never actually made. It could not
    /// check at all. `classifyLabelOwnership` is the pure half of `belong` that tells the two apart;
    /// tested directly here rather than through `belong`/`applyLabel`, because `MailStore` (GRDB-backed,
    /// a `final class` over `any DatabaseWriter`) has no seam in this codebase to make a read throw on
    /// demand -- confirmed by reading its public surface rather than assumed.
    func testAStoreErrorIsRefusedWithItsOwnMessageNotTheCrossAccountOne() {
        let refusal = MailboxCoordinator.classifyLabelOwnership(
            owners: [], sawStoreError: true, label: receipts,
            knownAccounts: [Account(id: Self.second, email: "work@example.com")])
        XCTAssertEqual(refusal, "Couldn't check which account this mail belongs to.")
    }

    func testAGenuineCrossAccountMismatchIsRefusedWithTheCrossAccountMessage() {
        let refusal = MailboxCoordinator.classifyLabelOwnership(
            owners: [Account.migratedID], sawStoreError: false, label: receipts,
            knownAccounts: [Account(id: Self.second, email: "work@example.com")])
        XCTAssertEqual(refusal, "Receipts is a label in work@example.com. Mail from another account can't carry it.")
    }

    func testOwnersMatchingTheLabelsAccountIsAllowed() {
        let refusal = MailboxCoordinator.classifyLabelOwnership(
            owners: [Self.second], sawStoreError: false, label: receipts, knownAccounts: [])
        XCTAssertNil(refusal)
    }

    /// A partial read failure must not be judged by whatever owners DID come back: one target may have
    /// resolved to the label's own account while another target's read simply failed, and the failure
    /// is still unresolved, not evidence of a match.
    func testAStoreErrorWinsEvenWhenTheOwnersThatDidResolveMatch() {
        let refusal = MailboxCoordinator.classifyLabelOwnership(
            owners: [Self.second], sawStoreError: true, label: receipts,
            knownAccounts: [Account(id: Self.second, email: "work@example.com")])
        XCTAssertEqual(refusal, "Couldn't check which account this mail belongs to.")
    }

    // MARK: a multi-target sidebar drop is ONE decision, like the Label menu (label-polish item 1)

    /// The old `SidebarView` drop handler fired one `Task` PER dragged target, so a drag mixing
    /// accounts labelled the matching account's rows and refused the rest -- one status line per
    /// target, the last one left standing -- while the Label menu (`applyLabelToSelection`) refuses
    /// the whole selection as ONE decision. Same mail, two different outcomes depending on which
    /// control moved it. `applyDroppedTargets` is the coordinator method the drop handler now calls
    /// once with the WHOLE batch, so it can be tested without rendering `SidebarView`'s `.dropDestination`.
    func testADropMixingAccountsOntoAUserLabelRefusesWholeWithOneStatusLine() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.applyDroppedTargets([.thread("tA2"), .thread(account: Self.second, id: "tB3")],
                                    onto: .userLabel(receipts))
        let a = try await labels(s, "mA2"), b = try await labels(s, "mB3")
        XCTAssertFalse(a.contains("Label_3"), "refused whole, not half-applied the way the per-target loop used to")
        XCTAssertFalse(b.contains("Label_3"))
        XCTAssertEqual(c.statusMessage,
                       "Receipts is a label in work@example.com. Mail from another account can't carry it.")
    }

    func testADropOfOneAccountsMailOntoItsOwnUserLabelStillApplies() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.applyDroppedTargets([.thread(account: Self.second, id: "tB1"),
                                     .thread(account: Self.second, id: "tB3")], onto: .userLabel(receipts))
        let b1 = try await labels(s, "mB1"), b3 = try await labels(s, "mB3")
        XCTAssertTrue(b1.contains("Label_3"))
        XCTAssertTrue(b3.contains("Label_3"))
    }

    /// The commonest real drag: ONE row of the label's own account, dropped straight onto it. Applies,
    /// says so once, and queues the change for Gmail -- not just the two-target case above.
    func testADropOfASingleMatchingAccountTargetOntoAUserLabelApplies() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.applyDroppedTargets([.thread(account: Self.second, id: "tB3")], onto: .userLabel(receipts))
        let after = try await labels(s, "mB3")
        XCTAssertTrue(after.contains("Label_3"))
        XCTAssertEqual(c.statusMessage, "Labeled Receipts")
        let queued = try await s.pendingMutations(accountId: Self.second)
        XCTAssertFalse(queued.isEmpty, "the applied label must be queued for Gmail, not just written locally")
    }

    /// A system label carries no account identity (the same id in every mailbox), so mixed-account
    /// drops onto one still apply independently -- the rule above is specific to a USER label.
    func testADropMixingAccountsOntoASystemLabelStillAppliesToEachIndependently() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.applyDroppedTargets([.thread("tA2"), .thread(account: Self.second, id: "tB3")],
                                    onto: .systemLabel(id: "STARRED", name: "Starred"))
        let a = try await labels(s, "mA2"), b = try await labels(s, "mB3")
        XCTAssertTrue(a.contains("STARRED"))
        XCTAssertTrue(b.contains("STARRED"))
    }

    func testADropOntoAnItemThatIsNotADropTargetDoesNothing() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.applyDroppedTargets([.thread("tA2")], onto: .systemLabel(id: "SENT", name: "Sent"))
        let a = try await labels(s, "mA2")
        XCTAssertEqual(a, ["INBOX"])
    }

    func testTheLabelMenuRefusesAMixedSelection() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        c.selectFromList([.thread("tA2"), .thread(account: Self.second, id: "tB3")])
        await c.applyLabelToSelection(receipts)
        let a = try await labels(s, "mA2"), b = try await labels(s, "mB3")
        XCTAssertFalse(a.contains("Label_3"))
        XCTAssertFalse(b.contains("Label_3"), "refused whole, not half-applied")
    }

    func testMoveToAnotherAccountsLabelIsRefused() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        c.selectFromList(.thread("tA2"))
        await MoveDestinations.run(MoveDestination(name: "Receipts", icon: "tag", action: .label(receipts)),
                                   onSelectionOf: c)
        let after = try await labels(s, "mA2")
        XCTAssertFalse(after.contains("Label_3"))
        XCTAssertTrue(after.contains("INBOX"), "a refused move must not archive either")
        let queued = try await s.pendingMutations(accountId: Account.migratedID)
        XCTAssertTrue(queued.isEmpty, "a refused move must send nothing to Gmail")
    }

    func testMoveToItsOwnAccountsLabelMoves() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        c.selectFromList(.thread(account: Self.second, id: "tB3"))
        await MoveDestinations.run(MoveDestination(name: "Receipts", icon: "tag", action: .label(receipts)),
                                   onSelectionOf: c)
        let after = try await labels(s, "mB3")
        XCTAssertEqual(after, ["Label_3"])
    }

    // MARK: menus

    func testMoveToOffersOnlyTheViewedLabelsAccount() {
        let all = [travel, receipts,
                   UserLabel(account: Account.migratedID, labelID: "Label_7", name: "Work"),
                   UserLabel(account: Self.second, labelID: "Label_9", name: "Work")]
        let offered = MoveDestinations.sections(labels: all, viewing: .userLabel(receipts),
                                                canMoveToInbox: false, spam: .report).labels
        XCTAssertEqual(offered.map(\.action), [.label(UserLabel(account: Self.second, labelID: "Label_9", name: "Work"))],
                       "viewing second's Receipts: the one other destination is second's Work")
    }

    func testMoveToFromASystemMailboxOffersEveryAccountsLabels() {
        let all = [travel, receipts]
        let offered = MoveDestinations.sections(labels: all, viewing: .systemLabel(id: "INBOX", name: "Inbox"),
                                                canMoveToInbox: false, spam: .report).labels
        XCTAssertEqual(offered.count, 2, "both are offered, and each is refused against the other account's mail")
    }

    // MARK: review wave: captions, selection, management, bare ids

    /// The sidebar lists Receipts before Travel, so a first-match lookup by bare id named the wrong one.
    func testTheLabelCaptionNamesTheLabelActuallyWritten() async throws {
        let c = await coordinator(try await fixture())
        await c.applyLabel(.thread("tA2"), label: travel)
        XCTAssertEqual(c.statusMessage, "Labeled Travel")
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        c.selectFromList([.thread("tA2")])
        await c.applyLabelToSelection(travel)
        XCTAssertEqual(c.statusMessage, "Labeled Travel")
    }

    func testTheMoveCaptionNamesTheLabelActuallyWritten() async throws {
        let c = await coordinator(try await fixture())
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        c.selectFromList(.thread("tA2"))
        await c.moveSelection(to: travel)
        XCTAssertEqual(c.statusMessage, "Moved to Travel")
    }

    func testTheChipRemovalCaptionNamesTheOpenMailsLabel() async throws {
        let c = await coordinator(try await fixture())
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        await c.select(.thread("tA"))
        await c.removeLabelFromOpenConversation(labelID: "Label_3")
        XCTAssertEqual(c.statusMessage, "Removed Travel")
    }

    private struct RejectsTravel: MutationFlushing {
        func flush() async -> FlushOutcome {
            FlushOutcome(reverted: [RevertedChange(kind: .labels, added: ["Label_3"], removed: [],
                                                   accountId: Account.migratedID)])
        }
    }

    func testARejectedChangeNamesItsOwnAccountsLabel() async throws {
        let s = try await fixture()
        let c = MailboxCoordinator(store: s, flush: RejectsTravel(), scopeDefaults: .transient())
        await c.start()
        await c.applyLabel(.thread("tA2"), label: travel)
        XCTAssertEqual(c.statusMessage, "Couldn't label Travel. Undone.")
    }

    func testTheSelectedLabelFollowsItsSuffixAcrossAScopeChange() async throws {
        let c = await coordinator(try await fixture())
        let work = try XCTUnwrap(c.sidebar.userLabels.first { $0.account == Self.second && $0.labelID == "Label_9" })
        XCTAssertNotNil(work.accountSuffix, "fixture: under All Accounts the two Works are suffixed")
        await c.select(item: .userLabel(work))
        await c.setScope(.account(Self.second))
        let items = c.sidebar.sections.flatMap(\.items)
        let selection = try XCTUnwrap(c.selection)
        XCTAssertTrue(items.contains(selection), "the selected row is no longer any sidebar row")
        guard case .userLabel(let now) = selection else { return XCTFail("selection left the label") }
        XCTAssertEqual(now.id, work.id)
        XCTAssertEqual(c.selection?.displayName, "Work")
    }

    /// Records which account -- and, since Task 2's review, which label id -- each label-management
    /// call was made for. `create` has no id to record until AFTER the call returns one, so it always
    /// records an empty string there; it is not a label being ACTED ON the way the other four are.
    final class RecordingLabels: LabelManaging, @unchecked Sendable {
        var calls: [(String, String, String)] = []   // (method, accountId, labelID)
        var visibility: [(inLabelList: LabelVisibility.InLabelList?, inMessageList: LabelVisibility.InMessageList?)] = []
        /// Optional (GRE-511 final review item 4): most callers only read `calls` and never apply the
        /// label to real mail, so they pass none. A caller that DOES apply it -- linking the id this
        /// returns to a message -- needs the label to actually exist: `message_label` has a FOREIGN
        /// KEY on `(accountId, labelId)` referencing `label`, so linking an id never written there
        /// throws a constraint violation, silently swallowed inside
        /// `MailboxCoordinator.mutate`'s per-target catch (an apply that reports success but writes
        /// nothing). The real `LabelManager.create` always calls `store.upsertLabels([label])`; this
        /// mirrors that when a store is given.
        private let store: MailStore?
        /// Accounts whose `create` returns an id WITHOUT writing it to the store (GRE-511 leftovers fix
        /// round 1): simulates one account's write failing downstream of a successful create -- linking
        /// that id to a message throws the same foreign-key violation
        /// `testApplyingALabelThatCannotBeWrittenIsNotReportedAsApplied` exercises for a pre-existing
        /// ghost label, but reached here from a create that otherwise looks identical to a real one.
        private let ghostAccounts: Set<String>
        init(store: MailStore? = nil, ghostAccounts: Set<String> = []) {
            self.store = store
            self.ghostAccounts = ghostAccounts
        }
        // A distinct id per account (GRE-511 final review item 4), not one shared literal: Gmail
        // itself would never hand two accounts the same id for a NEW label, and a double that did
        // could not tell apart "each account got its own new label" from "one label id was applied
        // to both accounts' mail" -- the exact cross-account mistake this suite exists to catch.
        func create(name: String, accountId: String) async throws -> String {
            let id = "Label_new_\(accountId)"
            calls.append(("create", accountId, ""))
            if let store, !ghostAccounts.contains(accountId) {
                try await store.upsertLabels([Label(id: id, name: name, type: "user", accountId: accountId)])
            }
            return id
        }
        func rename(id: String, accountId: String, to name: String) async throws { calls.append(("rename", accountId, id)) }
        func setColour(id: String, accountId: String, background: String) async throws { calls.append(("colour", accountId, id)) }
        func setVisibility(id: String, accountId: String, inLabelList: LabelVisibility.InLabelList?,
                           inMessageList: LabelVisibility.InMessageList?) async throws {
            calls.append(("visibility", accountId, id)); visibility.append((inLabelList, inMessageList))
        }
        func delete(id: String, accountId: String) async throws { calls.append(("delete", accountId, id)) }
    }

    /// GRE-511 Task 3 removed the coordinator's `manageable` guard, so every one of these now reaches
    /// the seam, with B's own account and B's own label id -- not refused, and not the migrated
    /// account's same-id label either.
    func testManagingAnotherAccountsLabelGoesToThatAccount() async throws {
        let labels = RecordingLabels()
        let c = await coordinator(try await fixture(), labels: labels)
        await c.renameLabel(receipts, to: "Bills")
        await c.setLabelColour(receipts, background: "#fb4c2f")
        await c.setLabelVisibility(receipts, inLabelList: .hide, inMessageList: .show)
        await c.deleteLabel(receipts)
        XCTAssertEqual(labels.calls.map(\.0), ["rename", "colour", "visibility", "delete"])
        XCTAssertEqual(Set(labels.calls.map(\.1)), [Self.second],
                       "every call on B's label must be made with B's account")
        XCTAssertEqual(Set(labels.calls.map(\.2)), [receipts.labelID],
                       "and with B's own label id, not some other label")
    }

    /// Gmail keeps two settings per label. Picking one from the sidebar's menus sends only that one, so
    /// the other keeps whatever Gmail holds (review 2026-12-18, 2 #4: each menu sent "show" for the other,
    /// and choosing where a label appears on messages brought a hidden label back to the sidebar).
    func testEachVisibilityMenuChangesOnlyItsOwnSetting() async throws {
        let labels = RecordingLabels()
        let c = await coordinator(try await fixture(), labels: labels)
        await c.setLabelVisibility(receipts, inLabelList: .hide)
        await c.setLabelVisibility(receipts, inMessageList: .hide)
        XCTAssertEqual(labels.visibility.map(\.inLabelList), [.hide, nil])
        XCTAssertEqual(labels.visibility.map(\.inMessageList), [nil, .hide])
    }

    /// Passing since Task 2: the seam already carried the account for the ONE account that reached it.
    func testManagingTheFirstAccountsLabelPassesItsAccount() async throws {
        let labels = RecordingLabels()
        let c = await coordinator(try await fixture(), labels: labels)
        await c.renameLabel(travel, to: "Trips")
        XCTAssertEqual(labels.calls.map(\.1), [Account.migratedID])
        XCTAssertEqual(labels.calls.map(\.2), [travel.labelID])
    }

    /// Gmail's uniqueness rule is per mailbox (GRE-511 Task 3): a name only A uses is free in B, and a
    /// name B already has is refused -- checked against B's own labels only, not A's.
    ///
    /// Renames B's OWN "Work" (`Label_9`), not `receipts` (B's `Label_3`): `receipts` shares its bare
    /// id with A's Travel (also `Label_3`, the fixture's own deliberate collision), so a duplicate
    /// check that dropped the account filter would still exclude A's Travel from comparison by
    /// COINCIDENCE (same bare id as the label being renamed) and this test would not catch it -- fix
    /// round 1, controller finding. `Label_9` collides with nothing in A, so there is no such
    /// coincidence to hide behind here.
    func testRenameDuplicateCheckIsPerAccount() async throws {
        let c = await coordinator(try await fixture())
        let bWork = UserLabel(account: Self.second, labelID: "Label_9", name: "Work")
        // A has "Travel" (Label_3) and its own "Work" (Label_7); B's own labels are this Work
        // (Label_9) and "Receipts" (Label_3).
        XCTAssertNil(c.labelNameProblem("Travel", renaming: bWork),
                     "a name only A uses is free in B")
        XCTAssertNotNil(c.labelNameProblem("Receipts", renaming: bWork),
                        "a name B already has is refused")
    }

    /// Scoped to one account, the sheet has nothing to choose between: the label goes straight to that
    /// account, matching `ScopePicker.isDrawn`'s own single-account rule.
    func testNewLabelUnderOneAccountScopeGoesToThatAccount() async throws {
        let labels = RecordingLabels()
        let c = await coordinator(try await fixture(), labels: labels)
        await c.setScope(.account(Self.second))
        c.beginCreatingLabel(applyingToSelection: false)
        XCTAssertTrue(c.newLabelAccountChoices.isEmpty, "no picker when scoped to one account")
        let accountId = try XCTUnwrap(c.newLabelDefaultAccount, "one account is scoped, so there is always an answer")
        await c.createLabel(named: "Bills", accountId: accountId, applyingToSelection: false)
        XCTAssertEqual(labels.calls.map(\.1), [Self.second])
    }

    /// Under All Accounts the sheet offers both, defaulting to whichever account the selected sidebar
    /// item (here a user label) belongs to (spec 2.3).
    func testNewLabelUnderAllAccountsOffersAPickerDefaultingToTheSelection() async throws {
        let c = await coordinator(try await fixture())
        await c.select(item: .userLabel(receipts))
        c.beginCreatingLabel(applyingToSelection: false)
        XCTAssertEqual(Set(c.newLabelAccountChoices.map(\.id)), [Account.migratedID, Self.second])
        XCTAssertEqual(c.newLabelDefaultAccount, Self.second)
    }

    /// "New label and apply" over a real selection has its account(s) already decided BY the
    /// selection (spec 2.3, controller ruling fix round 1): a picker offering some OTHER account would
    /// be a choice `createLabel` never actually consults, since it groups the selection by its own
    /// accounts regardless of what the sheet's `accountId` says.
    func testNewLabelApplyingToASelectionSpanningBothAccountsOffersNoPicker() async throws {
        let c = await coordinator(try await fixture())
        c.selectFromList([.thread(account: Account.migratedID, id: "tA2"), .thread(account: Self.second, id: "tB3")])
        c.beginCreatingLabel(applyingToSelection: true)
        XCTAssertTrue(c.newLabelAccountChoices.isEmpty, "the selection decides the account; nothing to pick")
    }

    /// The duplicate check applies only to PLAIN "New Label…" (spec 2.3, controller ruling fix round
    /// 1): "New label and apply" reuses a same-named label in an account rather than refusing it
    /// (`createOrReuseLabel`), so refusing the name here first would block that reuse before it ever
    /// runs. Plain New Label has no reuse path, so its own duplicate is still caught.
    func testNewLabelProblemSkipsTheDuplicateCheckOnlyWhenApplyingToARealSelection() async throws {
        let c = await coordinator(try await fixture())
        c.selectFromList([.thread(account: Self.second, id: "tB3")])
        c.beginCreatingLabel(applyingToSelection: true)
        XCTAssertNil(c.newLabelProblem("Receipts", accountId: Self.second),
                     "apply mode reuses B's existing Receipts rather than refusing the name")
        c.beginCreatingLabel(applyingToSelection: false)
        XCTAssertNotNil(c.newLabelProblem("Receipts", accountId: Self.second),
                        "plain New Label still refuses a duplicate in the chosen account")
    }

    /// "New label and apply" over a selection spanning both accounts makes the label ONCE PER ACCOUNT
    /// the selection touches (spec 2.3), rather than one label id asked to mean something in mail it
    /// does not belong to. The sheet's own `accountId` (here A, the default) is not where either ends
    /// up: both accounts get their own, derived from the selection.
    func testNewLabelAndApplyAcrossBothAccountsCreatesOnePerAccount() async throws {
        let s = try await fixture()
        // `store: s` (GRE-511 final review item 4): `message_label` has a FOREIGN KEY on
        // `(accountId, labelId)` referencing `label`, so applying a brand-new id that was never
        // written to the `label` table throws a constraint violation -- caught and swallowed inside
        // `MailboxCoordinator.mutate`, which is why this surfaced as a silently no-op apply rather
        // than a crash. The real `LabelManager.create` always calls `store.upsertLabels([label])`
        // (`foundation/FarnsworthKit/Sources/GmailSync/LabelManager.swift`); this double now mirrors
        // that so "apply" has a real row to link against, matching what production actually writes.
        let labels = RecordingLabels(store: s)
        let c = await coordinator(s, labels: labels)
        c.selectFromList([.thread(account: Account.migratedID, id: "tA2"), .thread(account: Self.second, id: "tB3")])
        await c.createLabel(named: "Projects", accountId: Account.migratedID, applyingToSelection: true)
        XCTAssertEqual(labels.calls.filter { $0.0 == "create" }.map(\.1).sorted(),
                       [Account.migratedID, Self.second].sorted())
        // Each account's own new id lands on its own mail (GRE-511 final review item 4):
        // `RecordingLabels.create` returns a DISTINCT id per account, so this fails if a target's
        // account ever received the OTHER account's new label id rather than its own.
        let mA2 = try await s.labelIDs(forMessage: "mA2", accountId: Account.migratedID)
        let mB3 = try await s.labelIDs(forMessage: "mB3", accountId: Self.second)
        XCTAssertTrue(mA2.contains("Label_new_\(Account.migratedID)"), "A's mail carries A's own new label")
        XCTAssertFalse(mA2.contains("Label_new_\(Self.second)"), "A's mail must not carry B's new label")
        XCTAssertTrue(mB3.contains("Label_new_\(Self.second)"), "B's mail carries B's own new label")
        XCTAssertFalse(mB3.contains("Label_new_\(Account.migratedID)"), "B's mail must not carry A's new label")
    }

    /// The two-account apply above used to arm ONE undo per account, and `pendingUndo` is ONE slot, so
    /// only the LAST account's application survived to be reversed (GRE-511 leftovers). ⌘Z has to undo
    /// BOTH accounts' new labels in one step, the same way a bulk archive across accounts already does.
    func testOneUndoReversesAMultiAccountNewLabelAndApply() async throws {
        let s = try await fixture()
        // `store: s` for the same reason as the test above: a brand-new label id needs a real row in
        // the `label` table before it can be linked to a message.
        let labels = RecordingLabels(store: s)
        let c = await coordinator(s, labels: labels)
        c.selectFromList([.thread(account: Account.migratedID, id: "tA2"), .thread(account: Self.second, id: "tB3")])
        await c.createLabel(named: "Projects", accountId: Account.migratedID, applyingToSelection: true)
        // Both must actually be present BEFORE undo, or the assertions after undo would pass
        // vacuously against a batch that never applied both in the first place (fix round 1,
        // controller finding).
        let beforeA = try await s.labelIDs(forMessage: "mA2", accountId: Account.migratedID)
        let beforeB = try await s.labelIDs(forMessage: "mB3", accountId: Self.second)
        XCTAssertTrue(beforeA.contains("Label_new_\(Account.migratedID)"), "A's new label must have landed")
        XCTAssertTrue(beforeB.contains("Label_new_\(Self.second)"), "B's new label must have landed")
        await c.undo()
        let a = try await s.labelIDs(forMessage: "mA2", accountId: Account.migratedID)
        let b = try await s.labelIDs(forMessage: "mB3", accountId: Self.second)
        XCTAssertFalse(a.contains("Label_new_\(Account.migratedID)"))
        XCTAssertFalse(b.contains("Label_new_\(Self.second)"), "one undo must reverse BOTH accounts")
    }

    /// The partial-failure branch `mutate(pairs:)` shares with every other bulk label mutate (GRE-511
    /// leftovers fix round 1): B's create succeeds on the wire but its row is never written to the
    /// store (a "ghost" label, the same shape `testApplyingALabelThatCannotBeWrittenIsNotReportedAsApplied`
    /// uses for a pre-existing one), so linking it to B's mail throws a foreign-key violation while A's
    /// own write, attempted first, already landed. ⌘Z must still undo what DID land rather than nothing
    /// at all.
    ///
    /// `createLabel` sorts its accounts (`Account.migratedID` == "primary" sorts before "second"), so A
    /// is deterministically attempted before B's failure stops the batch -- without that sort, the
    /// `Dictionary` grouping's own iteration order (unstable run to run) would decide, nondeterministically,
    /// whether A's write is even attempted before B's failure is reached.
    func testAPartialFailureAcrossAccountsStillUndoesWhatLanded() async throws {
        let s = try await fixture()
        let labels = RecordingLabels(store: s, ghostAccounts: [Self.second])
        let c = await coordinator(s, labels: labels)
        c.selectFromList([.thread(account: Account.migratedID, id: "tA2"), .thread(account: Self.second, id: "tB3")])
        await c.createLabel(named: "Projects", accountId: Account.migratedID, applyingToSelection: true)

        let afterApplyA = try await s.labelIDs(forMessage: "mA2", accountId: Account.migratedID)
        let afterApplyB = try await s.labelIDs(forMessage: "mB3", accountId: Self.second)
        XCTAssertTrue(afterApplyA.contains("Label_new_\(Account.migratedID)"), "A's write landed before B's failure")
        XCTAssertFalse(afterApplyB.contains("Label_new_\(Self.second)"), "B's write never landed (no row to link)")
        // GRE-511 final review item 2: `mutate(pairs:)`'s OWN partial-failure line must stand --
        // `createLabel` used to overwrite it with its own success text ("Label created in 2 accounts"),
        // since a bare `wrote = !deltas.isEmpty` Bool could not tell "partial" apart from "wrote".
        XCTAssertEqual(c.statusMessage, "Couldn't save all of that. Press ⌘Z to undo the rest.",
                       "mutate's own partial-failure line must stand, not createLabel's success text")

        await c.undo()
        let afterUndoA = try await s.labelIDs(forMessage: "mA2", accountId: Account.migratedID)
        XCTAssertFalse(afterUndoA.contains("Label_new_\(Account.migratedID)"), "undo covers what landed")
    }

    /// GRE-512 spec 3.5: "new label and apply" whose apply was REVERTED by the flush must show the
    /// revert notice, not `createLabel`'s own success text -- the same "already said" mechanism the
    /// PARTIAL-failure case above already gets. Before the fix, `mutate(pairs:)`'s `MutateOutcome`
    /// told `createLabel` nothing about what the flush (already run, inside `applyStoreChange`) had
    /// done, so `writeLabel` re-showed "Label created" over the revert notice `applyStoreChange` had
    /// already put on screen (`RejectsTravel` above, reused here to force a revert regardless of what
    /// actually queued).
    func testANewLabelAndApplyRevertedByTheFlushShowsTheRevertNoticeNotLabelCreated() async throws {
        let s = try await fixture()
        let labels = RecordingLabels(store: s)
        let c = MailboxCoordinator(store: s, flush: RejectsTravel(), labels: labels, scopeDefaults: .transient())
        await c.start()
        c.selectFromList(.thread(account: Account.migratedID, id: "tA2"))

        await c.createLabel(named: "Projects", accountId: Account.migratedID, applyingToSelection: true)

        XCTAssertEqual(c.statusMessage, "Couldn't label Travel. Undone.",
                       "the flush's revert notice must stand, not createLabel's own success text")
    }

    /// GRE-512 fix round 1 (controller finding): a flush drains EVERY account's queue, not only what
    /// THIS action just queued (`applyStoreChange`'s own doc comment), so `.nothingNeeded` -- every
    /// target already carried the label being reused, nothing of THIS action's own was even queued --
    /// can still coincide with an EARLIER, unrelated mutation being permanently rejected by the very
    /// same flush. `RejectsTravel` stands in for that unrelated rejection (it reports one regardless of
    /// what is actually queued, the same fake `testARejectedChangeNamesItsOwnAccountsLabel` uses).
    /// `applyStoreChange` has already shown ITS revert notice by the time `createLabel` returns "Label
    /// applied"; that must not overwrite it.
    func testCreateLabelReusingALabelWhileAnUnrelatedFlushRevertsShowsTheRevertNoticeNotLabelApplied() async throws {
        let s = try await fixture()
        let c = MailboxCoordinator(store: s, flush: RejectsTravel(), scopeDefaults: .transient())
        await c.start()
        // tB1/mB1 already carries second's Label_3 ("Receipts") -- see the fixture's header comment --
        // so this reuse needs no write of its own (`.nothingNeeded`).
        c.selectFromList([.thread(account: Self.second, id: "tB1")])

        await c.createLabel(named: "Receipts", accountId: Self.second, applyingToSelection: true)

        XCTAssertEqual(c.statusMessage, "Couldn't label Travel. Undone.",
                       "an unrelated mutation reverted by the same flush must not be hidden behind "
                       + "this action's own 'Label applied'")
    }

    /// GRE-512 fix round 1 (controller finding): the same reasoning as the `.nothingNeeded` case above,
    /// for `.failed` -- a write that fails OUTRIGHT for this action can still coincide with an
    /// unrelated mutation being permanently rejected by the same flush. Before the fix, `.failed`
    /// returned its own failure line unconditionally, which would have overwritten
    /// `applyStoreChange`'s already-shown revert notice with a message about the WRONG failure.
    func testCreateLabelFailingOutrightWhileAnUnrelatedFlushRevertsShowsTheRevertNoticeNotTheFailureLine() async throws {
        let s = try await fixture()
        let labels = RecordingLabels(store: s, ghostAccounts: [Account.migratedID])
        let c = MailboxCoordinator(store: s, flush: RejectsTravel(), labels: labels, scopeDefaults: .transient())
        await c.start()
        c.selectFromList([.thread(account: Account.migratedID, id: "tA2")])

        await c.createLabel(named: "Projects", accountId: Account.migratedID, applyingToSelection: true)

        let after = try await s.labelIDs(forMessage: "mA2", accountId: Account.migratedID)
        XCTAssertFalse(after.contains("Label_new_\(Account.migratedID)"), "nothing landed")
        XCTAssertEqual(c.statusMessage, "Couldn't label Travel. Undone.",
                       "the flush's own revert notice must stand, not createLabel's own failure line")
    }

    /// GRE-511 final review item 2(a): a reused label already on EVERY selected message needs no write
    /// at all, so `mutate(pairs:)`'s deltas come back empty with nothing having thrown -- the exact same
    /// shape a total failure leaves behind. The old Bool (`wrote = !deltas.isEmpty`) could not tell them
    /// apart, so `createLabel` reported "Couldn't apply that label." even though nothing was wrong: B's
    /// mail already carried B's own "Receipts" (`Label_3`), and reusing that same name for the same
    /// selection has nothing left to do.
    func testCreateLabelReusingALabelAlreadyOnEveryTargetReportsSuccessNotFailure() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        // tB1/mB1 already carries second's Label_3 ("Receipts") -- see the fixture's header comment.
        c.selectFromList([.thread(account: Self.second, id: "tB1")])
        await c.createLabel(named: "Receipts", accountId: Self.second, applyingToSelection: true)
        let after = try await labels(s, "mB1")
        XCTAssertTrue(after.contains("Label_3"), "still carries it, exactly as before")
        XCTAssertEqual(c.statusMessage, "Label applied", "nothing needed writing; this must not read as a failure")
    }

    /// GRE-511 final review item 2: a write that fails OUTRIGHT (nothing landed at all) must still show
    /// the failure line, not `createLabel`'s own success text. The only account touched creates a
    /// "ghost" label -- `create` succeeds on the wire but writes no row -- so linking it throws a
    /// foreign-key violation on the very first (and only) pair, and `deltas` stays empty.
    func testCreateLabelWhoseOnlyAccountFailsOutrightShowsTheFailureLine() async throws {
        let s = try await fixture()
        let labels = RecordingLabels(store: s, ghostAccounts: [Account.migratedID])
        let c = await coordinator(s, labels: labels)
        c.selectFromList([.thread(account: Account.migratedID, id: "tA2")])
        await c.createLabel(named: "Projects", accountId: Account.migratedID, applyingToSelection: true)
        let after = try await s.labelIDs(forMessage: "mA2", accountId: Account.migratedID)
        XCTAssertFalse(after.contains("Label_new_\(Account.migratedID)"), "nothing landed")
        XCTAssertEqual(c.statusMessage, "Label created, but couldn't apply it.")
    }

    /// One of the two default-account branches `computeNewLabelDefaultAccount` had no test for: nothing
    /// is scoped to one account and no sidebar user label is selected, but there IS a real selection in
    /// the list -- the default follows THAT selection's account, per `orderedSelection.first`.
    func testNewLabelDefaultFallsBackToTheFirstSelectedTargetsAccount() async throws {
        let c = await coordinator(try await fixture())
        c.selectFromList([.thread(account: Self.second, id: "tB3")])
        c.beginCreatingLabel(applyingToSelection: false)
        XCTAssertEqual(c.newLabelDefaultAccount, Self.second)
    }

    /// The other untested branch: nothing scoped to one account, no sidebar user label selected, and no
    /// list selection either -- the default falls all the way back to the first account known, in
    /// sidebar order (`MailStore.accounts()`'s own `sortIndex, addedAt, id` ordering).
    func testNewLabelDefaultFallsBackToTheFirstKnownAccount() async throws {
        let c = await coordinator(try await fixture())
        c.beginCreatingLabel(applyingToSelection: false)
        XCTAssertEqual(c.newLabelDefaultAccount, Account.migratedID, "first in sidebar order")
    }

    /// An account that already has a same-named label must still take this account's mail (spec 3.4,
    /// decision 3): reusing it is what lets "New label and apply" succeed instead of hitting Gmail's own
    /// duplicate refusal. Nothing was actually CREATED, so the status must say so (controller ruling
    /// fix round 1): "Label created" would be false, not merely imprecise.
    func testNewLabelAndApplyReusesAnExistingSameNamedLabel() async throws {
        let s = try await fixture()
        let labels = RecordingLabels()
        let c = await coordinator(s, labels: labels)
        // B already has "Work" (Label_9); A has "Work" (Label_7).
        c.selectFromList([.thread(account: Self.second, id: "tB3")])
        await c.createLabel(named: "Work", accountId: Self.second, applyingToSelection: true)
        XCTAssertTrue(labels.calls.filter { $0.0 == "create" }.isEmpty, "B's existing Work is reused")
        let mB3 = try await s.labelIDs(forMessage: "mB3", accountId: Self.second)
        XCTAssertTrue(mB3.contains("Label_9"))
        XCTAssertEqual(c.statusMessage, "Label applied", "nothing was created; \"Label created\" would be false")
    }

    /// One account signed in shows no picker at all, and the label still goes somewhere sensible.
    func testOneAccountShowsNoNewLabelPicker() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        c.beginCreatingLabel(applyingToSelection: false)
        XCTAssertTrue(c.newLabelAccountChoices.isEmpty)
        XCTAssertEqual(c.newLabelDefaultAccount, Account.migratedID)
    }

    /// The bare-id form is for SYSTEM labels. A user id has no account, so it must not write at all.
    func testTheBareIdFormRefusesAUserLabelId() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.applyLabel(.thread("tA2"), labelID: "Label_3")
        let after = try await labels(s, "mA2")
        XCTAssertFalse(after.contains("Label_3"))
        await c.applyLabel(.thread("tA2"), labelID: "STARRED")
        let starred = try await labels(s, "mA2")
        XCTAssertTrue(starred.contains("STARRED"), "system labels still apply by id")
    }

    func testUndoingAnOwnAccountLabelRemovesThatAccountsRow() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.applyLabel(.thread(account: Self.second, id: "tB3"), label: receipts)
        let applied = try await labels(s, "mB3")
        XCTAssertTrue(applied.contains("Label_3"))
        await c.undo()
        let undone = try await labels(s, "mB3")
        XCTAssertFalse(undone.contains("Label_3"))
        let untouched = try await labels(s, "mA")
        XCTAssertTrue(untouched.contains("Label_3"), "undo must not touch primary's same-id Travel")
    }

    func testMoveInsideASecondAccountLabelRemovesItsOwnSourceLabel() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        let bWork = UserLabel(account: Self.second, labelID: "Label_9", name: "Work")
        await c.select(item: .userLabel(receipts))
        c.selectFromList(.thread(account: Self.second, id: "tB1"))
        await c.moveSelection(to: bWork)
        let moved = try await labels(s, "mB1")
        XCTAssertTrue(moved.contains("Label_9"))
        XCTAssertFalse(moved.contains("Label_3"), "the source label (second's Receipts) stays")
        XCTAssertFalse(moved.contains("INBOX"))
        let other = try await labels(s, "mA")
        XCTAssertTrue(other.contains("Label_3"), "primary's Travel must be untouched")
    }

    // MARK: GRE-511 final review item 2 -- the label sheets join isModalPresented

    /// Both accounts already set up (unlike `fixture()`, which leaves `setupCompletedAt` nil): these
    /// tests check `isModalPresented` is FALSE at rest, and a pending Account Added sheet (GRE-384)
    /// would already make that true for a reason unrelated to what is under test here.
    private func modalTestFixture() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com",
                                          sortIndex: 0, setupCompletedAt: Date(timeIntervalSince1970: 1)))
        try await s.upsertAccount(Account(id: Self.second, email: "work@example.com",
                                          sortIndex: 1, setupCompletedAt: Date(timeIntervalSince1970: 1)))
        return s
    }

    /// The New Label sheet has a text field, and ⌘⌫ in it is also Cocoa's `deleteToBeginningOfLine`
    /// -- GRE-440's hazard exactly, now reachable from the sidebar's label menu. `isCreatingLabel` is
    /// coordinator-owned, so it joins `isModalPresented` directly. (The Rename sheet and Delete
    /// confirmation used to join through `viewDidPresentModal`/`viewDidDismissModal` instead, back
    /// when they were `SidebarView` `@State`; GRE-513 moved them to the same coordinator-owned,
    /// directly-joining shape as this one -- see `LabelDialogTests`.)
    func testTheNewLabelSheetCountsAsAModalPresentation() async throws {
        let c = await coordinator(try await modalTestFixture())
        XCTAssertFalse(c.isModalPresented)
        c.beginCreatingLabel(applyingToSelection: false)
        XCTAssertTrue(c.isModalPresented, "menu accelerators would fire behind the New Label sheet")
        c.isCreatingLabel = false
        XCTAssertFalse(c.isModalPresented)
    }
}

extension UserLabel {
    /// A migrated-account label, for the single-account fixtures most suites use.
    static func primary(_ id: String, _ name: String? = nil) -> UserLabel {
        UserLabel(account: Account.migratedID, labelID: id, name: name ?? id)
    }
}

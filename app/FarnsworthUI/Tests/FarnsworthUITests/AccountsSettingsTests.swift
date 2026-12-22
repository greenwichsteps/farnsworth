import XCTest
@testable import FarnsworthUI
import MailStore

@MainActor
final class AccountsSettingsTests: XCTestCase {
    actor FakeAccounts: AccountManaging {
        private(set) var added = 0
        private(set) var removed: [String] = []
        private let store: MailStore
        private let failAdd: Error?
        init(store: MailStore, failAdd: Error? = nil) { self.store = store; self.failAdd = failAdd }
        func addAccount(services: Set<GoogleService>) async throws -> String {
            added += 1
            if let failAdd { throw failAdd }
            let id = "added-\(added)"
            try await store.upsertAccount(Account(id: id, email: "\(id)@x.com", sortIndex: 99))
            return id
        }
        func removeAccount(id: String) async throws {
            removed.append(id)
            try await store.removeAccount(id: id)
        }
        func reauthorize(id: String) async throws {}
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
    }
    /// Used by ONE test, to prove `remove(id:)` genuinely reloads `rows` from the store rather than
    /// filtering the old ones in place. Those two implementations are indistinguishable by id set
    /// alone -- both leave the same accounts present -- so this fake also reorders whatever remains,
    /// on the STORE, as a side effect of the removal (review GRE-205 task 8 fix round 1, Minor 2).
    /// Reordering is not a realistic thing for account removal itself to do; it stands in for ANY
    /// concurrent write landing between the seam's remove and the model reading `rows` back, which is
    /// exactly the class of bug "reload from the store" exists to make impossible. A local filter
    /// would keep the remaining rows in the order `load()` first saw them; only a genuine re-read
    /// would see the reversed order.
    actor ReorderingFakeAccounts: AccountManaging {
        private(set) var removed: [String] = []
        private let store: MailStore
        init(store: MailStore) { self.store = store }
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func removeAccount(id: String) async throws {
            removed.append(id)
            try await store.removeAccount(id: id)
            let remaining = try await store.accounts().map(\.id)
            try await store.setAccountOrder(remaining.reversed())
        }
        func reauthorize(id: String) async throws {}
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
    }

    struct Refused: Error, LocalizedError { var errorDescription: String? { "That mailbox is already open." } }

    /// An add that never completes by itself, which is what closing the Google consent tab does:
    /// nothing reaches the loopback, so the real sign-in waits out a 300s backstop. Each call parks
    /// in a cancellable sleep and records whether cancellation reached it, because a Cancel that only
    /// resets the spinner leaves the real OAuth wait holding its loopback port for five minutes.
    actor HangingAccounts: AccountManaging {
        private(set) var started = 0
        private(set) var cancelled = 0
        func addAccount(services: Set<GoogleService>) async throws -> String {
            started += 1
            do { try await Task.sleep(for: .seconds(3600)) } catch { cancelled += 1; throw error }
            return "never"
        }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connectIdentity(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
    }

    /// Records that a task ran to completion, so a test can await the REAL unwind with a deadline
    /// (the `SessionModelTests` shape: asserting only the synchronous state write is a false negative).
    actor Done { private(set) var isSet = false; func set() { isSet = true } }

    private func waitFor(_ predicate: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    private func store(_ ids: [String]) async throws -> MailStore {
        let s = try MailStore()
        for (i, id) in ids.enumerated() {
            try await s.upsertAccount(Account(id: id, email: "\(id)@example.com", sortIndex: i))
        }
        return s
    }

    func testItListsAccountsInOrderWithTheirAddresses() async throws {
        let s = try await store([Account.migratedID, "second"])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        await m.load()
        XCTAssertEqual(m.rows.map(\.id), [Account.migratedID, "second"])
        XCTAssertEqual(m.rows.map(\.address), ["primary@example.com", "second@example.com"])
    }

    /// Review 4-accounts-signin #3: a fresh Mac's store holds the migration's placeholder (no address,
    /// never synced), which listed as an account titled "primary". It is not one.
    func testTheFreshStoresPlaceholderIsNotListed() async throws {
        let s = try MailStore()
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        await m.load()
        XCTAssertEqual(m.rows.map(\.id), [])
        await m.refreshRows()
        XCTAssertEqual(m.rows.map(\.id), [])
    }

    func testDraggingAnAccountPersistsTheNewOrder() async throws {
        let s = try await store([Account.migratedID, "second"])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        await m.load()
        await m.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        let v1 = try await s.accounts().map(\.id)
        XCTAssertEqual(v1, ["second", Account.migratedID])
    }

    /// Live check, 2026-12-05: a drag in Settings saved the new order, but the mailbox window kept the
    /// old one (picker, Go menu, ⌃⌘1) until relaunch, because nothing told it. The new order is
    /// reported, as adding or removing an account is.
    func testDraggingAnAccountReportsTheNewOrder() async throws {
        let s = try await store([Account.migratedID, "second"])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        await m.load()
        var reported: [String]?
        m.onAccountsChanged = { reported = $0.map(\.id) }
        await m.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        XCTAssertEqual(reported, ["second", Account.migratedID])
    }

    /// A plain id-set check here cannot tell "reload `rows` from the store" apart from "filter the
    /// old rows locally" -- both drop the same account -- so this uses `ReorderingFakeAccounts` and a
    /// THIRD account whose order can tell the two implementations apart (review GRE-205 task 8 fix
    /// round 1, Minor 2). See that type's doc comment.
    func testRemovingAnAccountDropsItFromTheListAndTheStore() async throws {
        let s = try await store([Account.migratedID, "second", "third"])
        let fake = ReorderingFakeAccounts(store: s)
        let m = AccountsSettingsModel(store: s, accounts: fake)
        await m.load()
        await m.remove(id: "second")
        // `XCTAssertEqual(await …)` does not compile: its parameters are autoclosures, which cannot
        // contain `await` here. Assign to a `let` first.
        let removed = await fake.removed
        XCTAssertEqual(removed, ["second"])
        // The fake reversed [primary, third] to [third, primary] on the STORE as its own side effect
        // of the remove. A model that reloads `rows` from the store afterward sees that reversed
        // order; one that merely filtered its OLD `rows` (loaded as [primary, second, third]) in
        // place would still show [primary, third] -- the order `load()` first saw them in.
        XCTAssertEqual(m.rows.map(\.id), ["third", Account.migratedID],
                       "rows were not reloaded from the store after remove")
    }

    /// The confirmation has to say where the mail still is, or "delete" reads as "lose".
    func testTheConfirmationNamesTheAccountAndSaysGmailKeepsTheMail() async throws {
        let s = try await store([Account.migratedID, "second"])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        await m.load()
        let message = m.confirmationMessage(for: "second")
        XCTAssertTrue(message.contains("second@example.com"))
        XCTAssertTrue(message.lowercased().contains("gmail"), "it did not say the mail survives in Gmail")
    }

    // MARK: what has not reached Gmail (review 2026-12-18, sync #2)

    /// Stands in for Gmail: takes the queue, refuses to (offline), or never answers.
    actor Queue: AccountManaging {
        enum Gmail { case takes, offline, stuck }
        private let store: MailStore
        private let gmail: Gmail
        init(store: MailStore, gmail: Gmail) { self.store = store; self.gmail = gmail }
        func sendQueuedChanges(id: String) async {
            switch gmail {
            case .takes: for m in (try? await store.pendingMutations(accountId: id)) ?? [] { try? await store.deleteMutation(id: m.id) }
            case .offline: break
            case .stuck: await Task { try? await Task.sleep(for: .seconds(3)) }.value
            }
        }
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
        func connectIdentity(id: String) async throws {}
    }

    /// `changes` label changes and `sends` Outbox messages waiting in "second", and one of each in the other
    /// account, which must never be counted.
    private func storeWithUnsent(changes: Int, sends: Int) async throws -> MailStore {
        let s = try await store([Account.migratedID, "second"])
        for (account, changes, sends) in [(Account.migratedID, 1, 1), ("second", changes, sends)] {
            try await s.upsertThreads([Thread(id: "t", accountId: account)])
            try await s.upsertMessages([Message(id: "m", threadId: "t", accountId: account)])
            for i in 0..<changes {
                try await s.enqueueMutation(PendingMutation(id: "\(account)-\(i)", messageId: "m", addLabelIDs: ["STARRED"],
                                                            removeLabelIDs: [], accountId: account))
            }
            for i in 0..<sends {
                try await s.insertOutbox(OutboxEntry(id: "\(account)-\(i)", draftId: "d", threadId: nil, toSummary: "x",
                                                     subject: "S", status: "failed", attempts: 6, lastError: nil,
                                                     createdAt: Date(), accountId: account))
            }
        }
        return s
    }

    func testRemovingOfflineSaysWhatHasNotReachedGmailAndWillBeDiscarded() async throws {
        let s = try await storeWithUnsent(changes: 3, sends: 1)
        let m = AccountsSettingsModel(store: s, accounts: Queue(store: s, gmail: .offline))
        await m.load()
        let removal = await m.prepareRemoval(id: "second")
        let text = try XCTUnwrap(removal).message
        XCTAssertTrue(text.contains("3 changes"), text)
        XCTAssertTrue(text.contains("discarded"), text)
        XCTAssertTrue(text.contains("1 message"), text)
        XCTAssertTrue(text.contains("will not be sent"), text)
        XCTAssertFalse(text.contains("untouched"), text)
        XCTAssertEqual(m.rows.count, 2, "asking removed something")
    }

    func testQueuedChangesAreSentBeforeAskingSoNothingIsLeftToWarnAbout() async throws {
        let s = try await storeWithUnsent(changes: 2, sends: 0)
        let m = AccountsSettingsModel(store: s, accounts: Queue(store: s, gmail: .takes))
        await m.load()
        let removal = await m.prepareRemoval(id: "second")
        XCTAssertEqual(removal?.message, m.confirmationMessage(for: "second"))
    }

    func testAStuckSendDoesNotHoldTheQuestion() async throws {
        let s = try await storeWithUnsent(changes: 1, sends: 0)
        let m = AccountsSettingsModel(store: s, accounts: Queue(store: s, gmail: .stuck))
        await m.load()
        let start = ContinuousClock.now
        let removal = await m.prepareRemoval(id: "second", waiting: .milliseconds(100))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertTrue(removal?.message.contains("1 change ") ?? false, removal?.message ?? "nil")
        XCTAssertFalse(m.isPreparingRemoval)
    }

    /// Removing the LAST account is allowed and must tell the session, or the app sits on an empty
    /// mailbox with no route back to onboarding.
    func testRemovingTheLastAccountReportsThatNoneAreLeft() async throws {
        let s = try await store([Account.migratedID])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        var reportedEmpty = false
        m.onAccountsChanged = { remaining in reportedEmpty = remaining.isEmpty }
        await m.load()
        await m.remove(id: Account.migratedID)
        XCTAssertTrue(reportedEmpty)
    }

    /// The first account used to be refused while a second survived (GRE-205 fix wave C1), because
    /// the vacation responder was built from its credentials alone. Vacation now takes the account per
    /// call (founder, 2026-09-29), so nothing is bound to the first account and it goes like any other.
    func testTheFirstAccountCanBeRemovedWhileASecondSurvives() async throws {
        let s = try await store([Account.migratedID, "second"])
        let fake = FakeAccounts(store: s)
        let m = AccountsSettingsModel(store: s, accounts: fake)
        await m.load()

        await m.remove(id: Account.migratedID)

        let removed = await fake.removed
        XCTAssertEqual(removed, [Account.migratedID])
        XCTAssertEqual(m.rows.map(\.id), ["second"])
        XCTAssertNil(m.errorMessage)
    }

    func testARefusedAddIsShownAndLeavesTheListAlone() async throws {
        let s = try await store([Account.migratedID])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s, failAdd: Refused()))
        await m.load()
        await m.add(services: Set(GoogleService.allCases))
        XCTAssertEqual(m.rows.map(\.id), [Account.migratedID])
        XCTAssertEqual(m.errorMessage, "That mailbox is already open.")
        XCTAssertFalse(m.isAdding, "the Add button stayed spinning after a refusal")
    }

    // MARK: task 11 -- the persistent surface for a failure the transient status line already announced.

    /// A row whose account is currently reported failing shows the message, not the ordinary idle
    /// caption -- "somewhere to look afterwards" for a user who saw the transient line and came here.
    func testAFailedAccountShowsItsMessageInTheRowState() async throws {
        let s = try await store([Account.migratedID, "second"])
        let failure = AccountSyncFailure(accountId: "second", email: "second@example.com",
                                         message: "Could not reach this account.")
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s), currentFailures: { [failure] },
                                      currentSynced: { [Account.migratedID, "second"] })

        await m.load()

        XCTAssertEqual(m.rows.first(where: { $0.id == "second" })?.state,
                       .failed("Could not reach this account."))
        // The healthy account must not be tarred by the other one's problem.
        XCTAssertEqual(m.rows.first(where: { $0.id == Account.migratedID })?.state, .upToDate)
    }

    /// An `accountId == nil` failure means the account LIST itself could not be read, which is not
    /// about any one row -- there is nothing here to attribute it to, and it must not silently land on
    /// whichever account happens to be first.
    func testAnEnumerationFailureIsNotAttributedToAnyRow() async throws {
        let s = try await store([Account.migratedID])
        let failure = AccountSyncFailure(accountId: nil, email: nil, message: "boom")
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s), currentFailures: { [failure] },
                                      currentSynced: { [Account.migratedID] })

        await m.load()

        XCTAssertEqual(m.rows.map(\.state), [.upToDate])
    }

    /// A resolved failure must stop showing the moment the pane asks again -- `load()` here stands in
    /// for the pane being reopened after the account started syncing again.
    func testAResolvedFailureClearsOnTheNextLoad() async throws {
        let s = try await store([Account.migratedID, "second"])
        var failures = [AccountSyncFailure(accountId: "second", email: "second@example.com", message: "boom")]
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s), currentFailures: { failures },
                                      currentSynced: { [Account.migratedID, "second"] })
        await m.load()
        XCTAssertEqual(m.rows.first(where: { $0.id == "second" })?.state, .failed("boom"))

        failures = []
        await m.load()

        XCTAssertEqual(m.rows.first(where: { $0.id == "second" })?.state, .upToDate)
    }

    // MARK: - Cancelling an add (the GRE-270 hang, reintroduced by GRE-205's Settings entry point)

    /// Closing the consent tab sends nothing back, so an add from Settings spun for the full 300s
    /// backstop with no way out, and the Add button stayed disabled throughout. Founder-reported
    /// 2026-09-25 on the first live try of GRE-205.
    func testCancellingAnAddStopsTheSpinnerAndCancelsTheSignIn() async throws {
        let s = try await store([Account.migratedID])
        let fake = HangingAccounts()
        let m = AccountsSettingsModel(store: s, accounts: fake)
        await m.load()

        let done = Done()
        let adding = Task { await m.add(services: Set(GoogleService.allCases)); await done.set() }
        let started = await waitFor { await fake.started == 1 }
        XCTAssertTrue(started, "add never reached the seam")
        XCTAssertTrue(m.isAdding)

        m.cancelAdd()
        XCTAssertFalse(m.isAdding, "Cancel must clear the spinner at once, not after the unwind")

        let finished = await waitFor { await done.isSet }
        adding.cancel()
        XCTAssertTrue(finished, "cancel did not unwind the add within 2s")
        let cancelled = await fake.cancelled
        XCTAssertEqual(cancelled, 1, "Cancel reset the spinner but the sign-in itself kept waiting")
        XCTAssertFalse(m.isAdding)
        XCTAssertNil(m.errorMessage, "a user's own cancel is not an error")
        XCTAssertEqual(m.rows.map(\.id), [Account.migratedID])
    }

    /// Ownership, not error type, decides who may write state (the `SessionModel.signIn` rule). A
    /// cancelled add that unwinds AFTER a newer add has started must not clear the newer one's
    /// spinner, or its Cancel button disappears while that sign-in is still waiting.
    func testALateUnwindingCancelledAddDoesNotClearANewerAdd() async throws {
        let s = try await store([Account.migratedID])
        let fake = HangingAccounts()
        let m = AccountsSettingsModel(store: s, accounts: fake)
        await m.load()

        let firstDone = Done()
        let first = Task { await m.add(services: Set(GoogleService.allCases)); await firstDone.set() }
        _ = await waitFor { await fake.started == 1 }
        m.cancelAdd()
        let second = Task { await m.add(services: Set(GoogleService.allCases)) }
        _ = await waitFor { await fake.started == 2 }

        let unwound = await waitFor { await firstDone.isSet }
        XCTAssertTrue(unwound, "the first add did not unwind within 2s")
        XCTAssertTrue(m.isAdding, "the cancelled add's unwind cleared the newer add's spinner")

        m.cancelAdd()
        first.cancel(); second.cancel()
    }

    func testCancelWithNothingInFlightDoesNothing() async throws {
        let s = try await store([Account.migratedID])
        let m = AccountsSettingsModel(store: s, accounts: HangingAccounts())
        await m.load()
        m.cancelAdd()
        XCTAssertFalse(m.isAdding)
        XCTAssertNil(m.errorMessage)
    }

    // MARK: - Progressive sync: the pane stays current

    /// The founder's Settings window was open on Accounts when the second account's sync failed, and
    /// the pane showed nothing: `apply` read the failures only on load, add and remove. A failure
    /// that arrives while the pane is open must reach it.
    final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

    func testAFailureRecordedAfterTheListLoadedReachesItsRow() async throws {
        let s = try await store([Account.migratedID, "second"])
        let failures = Box<[AccountSyncFailure]>([])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s),
                                      currentFailures: { failures.value })
        await m.load()
        failures.value = [AccountSyncFailure(accountId: "second", email: "second@example.com",
                                             message: "Gmail is rate-limiting requests.")]
        m.refreshStates()
        XCTAssertEqual(m.rows.first(where: { $0.id == "second" })?.state, .failed("Gmail is rate-limiting requests."))
    }

    func testABackfillingAccountShowsItsProgress() async throws {
        let s = try await store([Account.migratedID, "second"])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s),
                                      currentBackfill: { ["second": BackfillProgress(done: 31_200, total: 134_003)] },
                                      currentSynced: { [Account.migratedID, "second"] })
        await m.load()
        XCTAssertEqual(m.rows.first(where: { $0.id == "second" })?.state, .syncing(done: 31_200, total: 134_003))
        XCTAssertEqual(m.rows.first(where: { $0.id == Account.migratedID })?.state, .upToDate)
    }

    /// A failure is the more urgent fact: it says the download has stopped.
    func testAFailureOutranksProgress() async throws {
        let s = try await store(["second"])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s),
                                      currentFailures: { [AccountSyncFailure(accountId: "second", email: nil, message: "x")] },
                                      currentBackfill: { ["second": BackfillProgress(done: 1, total: 2)] })
        await m.load()
        // A fresh `MailStore()` always carries the migration's own `Account.migratedID` ("primary")
        // row alongside "second" -- `store(["second"])` is not a single-account store -- so this reads
        // by id rather than `.first`, matching the other two tests in this section.
        XCTAssertEqual(m.rows.first(where: { $0.id == "second" })?.state, .failed("x"))
    }

    /// FR-I4. The pane calls `refreshStates()` once a second; it must keep a drag's order, not
    /// rebuild the pre-drag list, while still picking up a state that changed after the drag.
    func testADraggedOrderSurvivesTheNextStateRefresh() async throws {
        let s = try await store([Account.migratedID, "second"])
        let progress = Box<[String: BackfillProgress]>([:])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s),
                                      currentBackfill: { progress.value })
        await m.load()
        await m.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        progress.value = ["second": BackfillProgress(done: 5, total: 9)]
        m.refreshStates()
        XCTAssertEqual(m.rows.map(\.id), ["second", Account.migratedID], "the drag must not snap back")
        XCTAssertEqual(m.rows.first?.state, .syncing(done: 5, total: 9))
        XCTAssertEqual(m.rows.first?.address, "second@example.com")
    }

    // MARK: GRE-384 -- nicknames, the Account Added sheet, and Edit Account

    func testARowIsTitledByItsNicknameAndKeepsItsAddress() async throws {
        let s = try await store([Account.migratedID, "second"])
        try await s.saveAccountSetup(id: "second", nickname: "Work", categorizedInbox: false,
                                     splitCategories: [], completedAt: Date())
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        await m.load()
        XCTAssertEqual(m.rows.map(\.title), ["primary@example.com", "Work"])
        XCTAssertEqual(m.rows.map(\.address), ["primary@example.com", "second@example.com"])
        m.refreshStates()
        XCTAssertEqual(m.rows.map(\.title), ["primary@example.com", "Work"], "a state refresh lost the title")
    }

    func testAnAddOffersTheAccountAddedSheetForTheNewAccount() async throws {
        let s = try await store([Account.migratedID])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        await m.load()
        await m.add(services: Set(GoogleService.allCases))
        XCTAssertEqual(m.setup?.accountID, "added-1")
        XCTAssertEqual(m.setup?.purpose, .added)
    }

    func testARefusedAddOffersNoSheet() async throws {
        let s = try await store([Account.migratedID])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s, failAdd: Refused()))
        await m.load()
        await m.add(services: Set(GoogleService.allCases))
        XCTAssertNil(m.setup)
    }

    func testContinuingSavesAndTellsTheMailbox() async throws {
        let s = try await store([Account.migratedID])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        await m.load()
        await m.add(services: Set(GoogleService.allCases))
        var reported: [String] = []
        m.onAccountsChanged = { reported = $0.map(\.id) }
        let setup = try XCTUnwrap(m.setup)
        setup.nickname = "Side project"
        setup.categorizedInbox = true

        await m.finishSetup()

        XCTAssertNil(m.setup)
        let saved = try await s.account(id: "added-1")
        XCTAssertEqual(saved?.nickname, "Side project")
        XCTAssertEqual(saved?.categorizedInbox, true)
        XCTAssertNotNil(saved?.setupCompletedAt)
        XCTAssertEqual(reported, [Account.migratedID, "added-1"], "the mailbox was not told")
        XCTAssertEqual(m.rows.last?.title, "Side project")
    }

    // MARK: Final review M2

    /// M2(a): the pane tells the mailbox which account's sheet it has up, so the mailbox does not
    /// present the same account a second time, and when it has none.
    func testThePaneReportsWhichAccountItIsSettingUp() async throws {
        let s = try await store([Account.migratedID, "second"])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        var reported: [String?] = []
        m.onAccountSetupChanged = { reported.append($0) }
        await m.load()

        await m.add(services: Set(GoogleService.allCases))
        await m.finishSetup()
        // Selecting an account for inline editing is not a sheet and is not reported.
        await m.select(id: "second")

        XCTAssertEqual(reported, ["added-1", nil])
    }

    /// M2(c), pre-flight NOTE 10: a nickname set from the MAILBOX's sheet reaches this pane's rows on
    /// its next refresh, and that refresh keeps a drag's order (the FR-I4 rule).
    func testANicknameSetElsewhereReachesTheRowsWithoutUndoingADrag() async throws {
        let s = try await store([Account.migratedID, "second"])
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s))
        await m.load()
        await m.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        // The store back in the pre-drag order, standing in for the drag's own write still in flight:
        // without it the store agrees with the rows and a refresh that re-sorted would pass too.
        try await s.setAccountOrder([Account.migratedID, "second"])
        try await s.saveAccountSetup(id: Account.migratedID, nickname: "Home", categorizedInbox: false,
                                     splitCategories: [], completedAt: Date())

        await m.refreshRows()

        XCTAssertEqual(m.rows.map(\.id), ["second", Account.migratedID], "the drag must not snap back")
        XCTAssertEqual(m.rows.map(\.title), ["second@example.com", "Home"], "the new nickname did not reach the row")
    }

    // MARK: Inline editing (founder, 2026-11-04: Apple Mail's layout, no edit sheet)

    private func twoAccounts() async throws -> (MailStore, AccountsSettingsModel, NotificationDefaults) {
        let s = try await store([Account.migratedID, "second"])
        let defaults = NotificationDefaults.transient()
        let m = AccountsSettingsModel(store: s, accounts: FakeAccounts(store: s), notificationDefaults: defaults)
        await m.load()
        return (s, m, defaults)
    }

    func testSelectingAnAccountShowsItsOwnStoredChoices() async throws {
        let (s, m, defaults) = try await twoAccounts()
        try await s.saveAccountSetup(id: "second", nickname: "Work", categorizedInbox: true,
                                     splitCategories: [.social], completedAt: Date())
        defaults.set(.allMail, for: "second")

        await m.select(id: "second")

        let d = try XCTUnwrap(m.detail)
        XCTAssertEqual(d.accountID, "second")
        XCTAssertEqual(d.nickname, "Work")
        XCTAssertTrue(d.categorizedInbox)
        XCTAssertEqual(d.splitCategories, [.social])
        XCTAssertEqual(d.notifications, .allMail)

        await m.select(id: Account.migratedID)
        XCTAssertEqual(m.detail?.accountID, Account.migratedID)
        XCTAssertEqual(m.detail?.nickname, "primary@example.com")
        XCTAssertEqual(m.detail?.categorizedInbox, false)

        await m.select(id: nil)
        XCTAssertNil(m.detail)
    }

    /// The write lands on the selected account and nowhere else, and the mailbox is told.
    func testACategorizedInboxEditSavesToTheSelectedAccountOnly() async throws {
        let (s, m, _) = try await twoAccounts()
        var reported: [String] = []
        m.onAccountsChanged = { reported = $0.map(\.id) }
        await m.select(id: "second")
        let d = try XCTUnwrap(m.detail)

        let untouched = try await s.account(id: Account.migratedID)
        d.categorizedInbox = true
        d.setSplit(.promotions, false)
        await m.saveDetail(d)

        let second = try await s.account(id: "second")
        XCTAssertEqual(second?.categorizedInbox, true)
        XCTAssertEqual(second?.splitCategories, Set(MailCategory.splittable).subtracting([.promotions]))
        let first = try await s.account(id: Account.migratedID)
        XCTAssertEqual(first?.categorizedInbox, false, "the other account changed too")
        XCTAssertEqual(first?.splitCategories, untouched?.splitCategories, "the other account changed too")
        XCTAssertEqual(reported, [Account.migratedID, "second"], "the mailbox was not told")
    }

    func testANotificationsEditWritesThatAccountOnlyAndCanGoBack() async throws {
        let (_, m, defaults) = try await twoAccounts()
        await m.select(id: "second")
        let d = try XCTUnwrap(m.detail)

        d.notifications = .none
        await m.saveDetail(d)
        XCTAssertEqual(defaults.setting(for: "second"), NotificationSetting.none)
        XCTAssertEqual(defaults.setting(for: Account.migratedID), .inbox, "the other account moved too")

        // Back to the value it opened with: still a change from what is now stored.
        d.notifications = .inbox
        await m.saveDetail(d)
        XCTAssertEqual(defaults.setting(for: "second"), .inbox, "going back to the first value was not written")
    }

    func testTheDescriptionIsNormalisedWhenCommitted() async throws {
        let (s, m, _) = try await twoAccounts()
        await m.select(id: "second")
        let d = try XCTUnwrap(m.detail)

        d.nickname = "  Work  "
        await m.saveDetail(d, committingDescription: true)
        var stored = try await s.account(id: "second")
        XCTAssertEqual(stored?.nickname, "Work")
        XCTAssertEqual(d.nickname, "Work", "the field should read as stored")
        XCTAssertEqual(m.rows.map(\.title), ["primary@example.com", "Work"])

        d.nickname = ""
        await m.saveDetail(d, committingDescription: true)
        stored = try await s.account(id: "second")
        XCTAssertNil(stored?.nickname)
        XCTAssertEqual(d.nickname, "second@example.com", "a cleared field shows the address")

        d.nickname = "SECOND@example.com"
        await m.saveDetail(d, committingDescription: true)
        stored = try await s.account(id: "second")
        XCTAssertNil(stored?.nickname, "the address itself is not a nickname")
    }

    /// A Description typed but not committed (no Return, focus not yet moved) is saved when another
    /// row is selected, to the account it was typed for.
    func testLeavingAnAccountSavesItsUncommittedDescription() async throws {
        let (s, m, _) = try await twoAccounts()
        await m.select(id: "second")
        m.detail?.nickname = "Side project"

        await m.select(id: Account.migratedID)

        let second = try await s.account(id: "second")
        XCTAssertEqual(second?.nickname, "Side project")
        let first = try await s.account(id: Account.migratedID)
        XCTAssertNil(first?.nickname, "the description went to the account selected next")
        XCTAssertEqual(m.detail?.accountID, Account.migratedID)
    }

    /// A change made while the previous change's write is still in flight is not dropped (the sheet's
    /// `save` ignores a second press; an inline edit must not).
    func testAnEditDuringASaveInFlightIsStillWritten() async throws {
        let (s, m, _) = try await twoAccounts()
        await m.select(id: "second")
        let d = try XCTUnwrap(m.detail)

        d.categorizedInbox = true
        let first = Task { await m.saveDetail(d) }
        var spins = 0
        while !d.isSaving && spins < 1000 { await Task.yield(); spins += 1 }
        XCTAssertTrue(d.isSaving, "the fixture must catch the first save in flight")
        d.setSplit(.forums, false)
        await m.saveDetail(d)
        await first.value

        let stored = try await s.account(id: "second")
        XCTAssertEqual(stored?.categorizedInbox, true)
        XCTAssertEqual(stored?.splitCategories.contains(.forums), false,
                       "the edit made during the first save was dropped")
    }
}

import XCTest
@testable import FarnsworthUI
import MailStore

/// A one-shot gate, order-independent the way `MailboxCoordinatorTests.TestSync`'s is: `release()` may
/// arrive before `wait()` is ever called, in which case the NEXT `wait()` returns immediately rather
/// than parking on a continuation nobody is left to resume. Lets a test hold one fetch open without
/// having to guess how many `Task.yield()`s it takes the other task to get there.
actor SettlingGate {
    private var cont: CheckedContinuation<Void, Never>?
    private var releaseRequested = false

    func wait() async {
        if releaseRequested { releaseRequested = false; return }
        await withCheckedContinuation { cont = $0 }
    }

    func release() {
        if let cont { cont.resume(); self.cont = nil } else { releaseRequested = true }
    }
}

/// GRE-511 Task 4: Settings > Labels and Settings > Filters pick which account they manage, rather
/// than being fixed at construction to the first account `SettingsView` finds (Task 2's stopgap).
///
/// Reuses `LabelCollisionTests.RecordingLabels` (accountId, id per call) rather than redefining it.
@MainActor
final class SettingsAccountPickerTests: XCTestCase {
    static let second = "second"

    /// primary (a@example.com) and "second" (b@example.com), each with its own `Label_3` -- the same
    /// bare id naming a DIFFERENT label in each mailbox, exactly the shape `LabelCollisionTests`
    /// documents: a fixture matching the default cannot see the account parameter (CLAUDE.md).
    private func fixture() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: Self.second, email: "b@example.com", sortIndex: 1))
        try await s.upsertLabels([
            Label(id: "Label_3", name: "Travel", type: "user", accountId: Account.migratedID),
            Label(id: "Label_3", name: "Receipts", type: "user", accountId: Self.second),
        ])
        return s
    }

    // MARK: Labels

    func testTheLabelsPaneListsOnlyThePickedAccount() async throws {
        let m = LabelSettingsModel(store: try await fixture(), labels: LabelCollisionTests.RecordingLabels(),
                                   accountId: Account.migratedID)
        await m.load()
        XCTAssertEqual(m.rows.map(\.name), ["Travel"])
        await m.selectAccount(Self.second)
        XCTAssertEqual(m.rows.map(\.name), ["Receipts"])
        XCTAssertEqual(m.accounts.map(\.id), [Account.migratedID, Self.second])
    }

    func testAddingALabelGoesToThePickedAccount() async throws {
        let labels = LabelCollisionTests.RecordingLabels()
        let m = LabelSettingsModel(store: try await fixture(), labels: labels, accountId: Account.migratedID)
        await m.selectAccount(Self.second)
        await m.create(name: "Bills")
        XCTAssertEqual(labels.calls.map(\.1), [Self.second])
    }

    /// `create` (unlike `rename`/`setColour`/`setVisibility`/`delete` since fix round 2's item 1, which
    /// take the `Row` directly and so read no shared state at all) still captures `accountId` itself,
    /// because a label being composed has no existing row to carry its own account. This is what pins
    /// `selectAccount` fetching the new account's data BEFORE adopting it: a `create` already
    /// dispatched against the OLD account (queued on this same actor, not yet run) gets its first turn
    /// while `accountId` still reads the OLD account, not the one the switch is moving to. Fix round 2,
    /// controller finding: the PREVIOUS version of this test used `rename` for this, which item 1 made
    /// read no shared state, so it stopped pinning anything distinct; verified by the mutation below
    /// (moving `self.accountId = accountId` before the fetch in `reload(for:)` fails this test).
    func testCreateGoesToTheAccountAdoptedBeforeAConcurrentSwitchLands() async throws {
        let labels = LabelCollisionTests.RecordingLabels()
        let m = LabelSettingsModel(store: try await fixture(), labels: labels, accountId: Account.migratedID)
        await m.load()
        async let createTask: Void = m.create(name: "Bills")
        await m.selectAccount(Self.second)
        _ = await createTask
        XCTAssertEqual(labels.calls.first?.1, Account.migratedID)
    }

    /// The controller's stale-result race (fix round 1): a fetch for the OLD account, still in flight
    /// when the picker moves on, must not land and overwrite what the newer pick already applied.
    /// `fetchGate` stands in for a slow store read -- `MailStore` has no seam for one the way
    /// `LabelManaging` has for a slow write.
    func testALateFetchForTheOldAccountDoesNotOverwriteANewerSwitch() async throws {
        let labels = LabelCollisionTests.RecordingLabels()
        let m = LabelSettingsModel(store: try await fixture(), labels: labels, accountId: Account.migratedID)
        await m.load()

        let gate = SettlingGate()
        m.fetchGate = { accountId in if accountId == Account.migratedID { await gate.wait() } }

        // Stands in for "a write on A" (its trailing reload is exactly this): a reload for the
        // CURRENT account, held open on the gate.
        let stale = Task { await m.load() }
        await Task.yield()   // give it a chance to reach the gate before the switch below runs

        await m.selectAccount(Self.second)
        XCTAssertEqual(m.accountId, Self.second)
        XCTAssertEqual(m.rows.map(\.name), ["Receipts"])

        await gate.release()
        _ = await stale.value

        // The stale reload for the migrated account must not have landed on top of the switch.
        XCTAssertEqual(m.accountId, Self.second)
        XCTAssertEqual(m.rows.map(\.name), ["Receipts"])
    }

    /// A write on an EXISTING row takes the `Row` the pane already holds and sends ITS stamped
    /// account, never the model's current `accountId` (fix round 2, controller item 1) -- the same
    /// reasoning `spec.accountId` already gives filters. Fix round 1's `account(ofRow:)` re-looked the
    /// bare id up in the model's CURRENT `rows`, which is hollow the moment `rows` has switched: `id`
    /// "Label_3" names a DIFFERENT label in each account (the fixture's own deliberate collision), so
    /// the re-lookup would find account B's "Label_3" once the picker moved there, not account A's row
    /// this call actually means. No gate or race needed here: capturing the row BEFORE a plain,
    /// fully-awaited switch and then acting on that captured row is already the failing shape.
    func testARowStampedWithADifferentAccountSendsItsOwnAccountRegardlessOfTheModelsCurrentPick() async throws {
        let labels = LabelCollisionTests.RecordingLabels()
        let m = LabelSettingsModel(store: try await fixture(), labels: labels, accountId: Account.migratedID)
        await m.load()
        let travel = try XCTUnwrap(m.rows.first { $0.name == "Travel" })   // stamped with Account.migratedID
        await m.selectAccount(Self.second)                                // model's CURRENT pick is now "second"
        await m.rename(travel, to: "Trips")
        let call = try XCTUnwrap(labels.calls.first)
        XCTAssertEqual(call.0, "rename")
        XCTAssertEqual(call.1, Account.migratedID)
        XCTAssertEqual(call.2, "Label_3")
    }

    /// The controller's second stale-result finding (fix round 2): `load()` -- including `write`'s own
    /// trailing reload -- must reload the account most recently REQUESTED, not whatever is still
    /// ADOPTED. Reproduced literally: gate the NEW account's fetch, start a switch to it, call `load()`
    /// while that switch is still in flight (standing in for a write on the OLD account finishing at
    /// that moment), release. Before the fix, `load()` read `accountId` (still the OLD account, since
    /// the switch had not yet adopted anything), reloaded it, won the generation race, and the picker
    /// silently reverted once the switch's own late result was dropped.
    func testAWritesTrailingReloadTargetsTheRequestedAccountNotTheAdoptedOne() async throws {
        let labels = LabelCollisionTests.RecordingLabels()
        let m = LabelSettingsModel(store: try await fixture(), labels: labels, accountId: Account.migratedID)
        await m.load()

        let gate = SettlingGate()
        var gateConsumed = false
        m.fetchGate = { accountId in
            if accountId == Self.second && !gateConsumed { gateConsumed = true; await gate.wait() }
        }

        let select = Task { await m.selectAccount(Self.second) }
        await Task.yield()   // let it reach the gate; requestedAccountId is already "second"

        // GRE-511 final review item 8: without this, a scheduling accident where `select` ran to
        // completion before `load()` even started would still pass -- `load()` would just reload the
        // already-adopted "second" account, exercising nothing. `accountId` still reading the OLD
        // account is what proves the switch's fetch is genuinely still gated open at this point.
        XCTAssertEqual(m.accountId, Account.migratedID, "the switch must still be pending before load() races it")

        await m.load()   // stands in for a write's trailing reload while the switch is still pending

        await gate.release()
        _ = await select.value

        XCTAssertEqual(m.accountId, Self.second)
        XCTAssertEqual(m.rows.map(\.name), ["Receipts"])
    }

    /// A rename that blocks until `release()` -- for `testBusyIsPerAccount`. `LabelManaging` has no
    /// seam of its own for a slow write the way `RecordingFilters`/`GatedEditFailure` below gate a slow
    /// filter call, so this stands in for one, the same way `SettlingGate` stands in for `MailStore`
    /// having none for a slow READ.
    ///
    /// A SECOND gate (`entered`), released the instant `rename` is actually called and BEFORE it parks
    /// on `gate`, so a test can await a positive signal that the write has genuinely reached the actor
    /// hop rather than guessing how many `Task.yield()`s that takes (fix round 1: one `Task.yield()`
    /// passed reliably alone but failed once running alongside the rest of the suite, since nothing
    /// guarantees the child task gets a full turn to reach its own first suspension point in exactly
    /// one yield under load). `LabelSettingsModel.write(key:)` inserts into `busy` synchronously, with
    /// no `await` in between, strictly before calling this method, so observing `rename` having been
    /// entered is also proof the busy insert already happened.
    actor GatedLabels: LabelManaging {
        private let gate = SettlingGate()
        private let entered = SettlingGate()
        func release() async { await gate.release() }
        func waitUntilRenameEntered() async { await entered.wait() }
        func create(name: String, accountId: String) async throws -> String { "Label_new_\(accountId)" }
        func rename(id: String, accountId: String, to name: String) async throws {
            await entered.release()
            await gate.wait()
        }
        func setColour(id: String, accountId: String, background: String) async throws {}
        func setVisibility(id: String, accountId: String, inLabelList: LabelVisibility.InLabelList?,
                           inMessageList: LabelVisibility.InMessageList?) async throws {}
        func delete(id: String, accountId: String) async throws {}
    }

    /// `busy` used to be a bare id (GRE-511 leftovers): A's Label_3 renaming would show B's OWN Label_3
    /// row busy too, since both accounts' fixture rows share the id, even though B's row has nothing in
    /// flight. `isBusy(_:)` is keyed by (account, id), so a write on one account's row must never freeze
    /// a same-id row that belongs to a different account.
    func testBusyIsPerAccount() async throws {
        let labels = GatedLabels()   // rename blocks until released
        let m = LabelSettingsModel(store: try await fixture(), labels: labels, accountId: Account.migratedID)
        await m.load()
        let aRow = try XCTUnwrap(m.rows.first)
        async let write: Void = m.rename(aRow, to: "Trips")
        await labels.waitUntilRenameEntered()
        // Proves the gate is genuinely holding the write open, and that `isBusy` reports true for the
        // account it actually belongs to -- without this, a broken `isBusy` that always returns false
        // would still pass the assertion below (fix round 1, controller finding).
        XCTAssertTrue(m.isBusy(aRow), "A's own row must be busy while its write is still gated open")
        await m.selectAccount(Self.second)
        let bRow = try XCTUnwrap(m.rows.first)
        XCTAssertEqual(aRow.id, bRow.id, "fixture: both accounts hold Label_3")
        XCTAssertFalse(m.isBusy(bRow))
        await labels.release()
        _ = await write
    }

    // MARK: Filters

    /// Records the account passed per call. `list(accountId:)` answers from `listed`, so a fixture can
    /// shape what each account's own filters look like without a live seam. An `actor`, not a plain
    /// class, so `list(accountId:)` can gate a specific account's call the way
    /// `MailboxCoordinatorTests.TestSync` gates `delta()` -- there is no `MailStore` seam for a slow
    /// READ, but this protocol IS the seam for a slow filter LIST.
    actor RecordingFilters: FilterManaging {
        struct ListFailed: Error {}

        let listed: [String: [MailFilterSpec]]
        /// Accounts whose `list(accountId:)` throws every time, rather than answering from `listed`
        /// (GRE-511 final review item 1).
        let throwingAccounts: Set<String>
        private(set) var creates: [(spec: MailFilterSpec, accountId: String)] = []
        private(set) var edits: [(id: String, accountId: String)] = []
        private(set) var deletes: [(id: String, accountId: String)] = []
        private var gatedAccount: String?
        private let gate = SettlingGate()

        init(listed: [String: [MailFilterSpec]] = [:], throwingAccounts: Set<String> = []) {
            self.listed = listed
            self.throwingAccounts = throwingAccounts
        }

        /// Gates the NEXT `list(accountId:)` call for this account only -- one-shot, like the gate
        /// itself.
        func gate(_ accountId: String) { gatedAccount = accountId }
        func release() async { await gate.release() }

        func list(accountId: String) async throws -> [MailFilterSpec] {
            if accountId == gatedAccount {
                gatedAccount = nil
                await gate.wait()
            }
            if throwingAccounts.contains(accountId) { throw ListFailed() }
            return listed[accountId] ?? []
        }
        func create(_ filter: MailFilterSpec, accountId: String) async throws {
            creates.append((filter, accountId))
        }
        func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws {
            edits.append((id, accountId))
        }
        func delete(id: String, accountId: String) async throws {
            deletes.append((id, accountId))
        }
    }

    /// `list` always succeeds; `edit` always throws -- for a save whose failure must survive `write`'s
    /// own trailing reload when that reload succeeds (GRE-514).
    actor FailingEdit: FilterManaging {
        struct EditFailed: Error {}
        func list(accountId: String) async throws -> [MailFilterSpec] {
            [MailFilterSpec(accountId: accountId, id: "f1", from: "x@y.com", removeLabelIds: ["INBOX"])]
        }
        func create(_ filter: MailFilterSpec, accountId: String) async throws {}
        func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws { throw EditFailed() }
        func delete(id: String, accountId: String) async throws {}
    }

    /// `list` throws on its first call, then succeeds -- for a failed list that must offer Retry rather
    /// than claim there are no filters, and a retry that then recovers (GRE-514).
    actor ThrowingThenSucceedingList: FilterManaging {
        struct ListFailed: Error {}
        private var hasThrown = false
        func list(accountId: String) async throws -> [MailFilterSpec] {
            guard hasThrown else {
                hasThrown = true
                throw ListFailed()
            }
            return [MailFilterSpec(accountId: accountId, id: "f1", from: "x@y.com", removeLabelIds: ["INBOX"])]
        }
        func create(_ filter: MailFilterSpec, accountId: String) async throws {}
        func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws {}
        func delete(id: String, accountId: String) async throws {}
    }

    /// `list` and `edit` both always throw -- the double-failure case (GRE-512 spec 3.5): a list that
    /// never succeeds, followed by a write whose own trailing reload ALSO fails. Before the fix,
    /// `write`'s catch stamped `errorSource = .write` whenever `requestedAccountId` had not moved,
    /// even over a reload that itself failed, which hid Retry over a list that was never read.
    actor FailingListAndEdit: FilterManaging {
        struct Failed: Error {}
        func list(accountId: String) async throws -> [MailFilterSpec] { throw Failed() }
        func create(_ filter: MailFilterSpec, accountId: String) async throws { throw Failed() }
        func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws { throw Failed() }
        func delete(id: String, accountId: String) async throws { throw Failed() }
    }

    /// `edit` for account A gates on `release()` before throwing -- for a write on A whose own network
    /// call is still in flight when the picker switches to and settles on B (GRE-514 fix round 1).
    /// `edit`/`list` for any other account always succeed immediately, so B's own switch is never
    /// blocked by this gate.
    actor GatedEditFailure: FilterManaging {
        struct EditFailed: Error {}
        private let gate = SettlingGate()
        private let entered = SettlingGate()

        func release() async { await gate.release() }
        /// Released the instant `edit` is actually called and BEFORE it parks on `gate`, so a test can
        /// await a positive signal that the write has genuinely reached the actor hop rather than
        /// guessing how many `Task.yield()`s that takes -- the same shape as
        /// `GatedLabels.waitUntilRenameEntered` above, and for the same reason (GRE-514 final review
        /// item 4: one bare `Task.yield()` passed reliably alone but is not a guaranteed signal once
        /// this runs alongside the rest of the suite under load).
        func waitUntilEditEntered() async { await entered.wait() }

        func list(accountId: String) async throws -> [MailFilterSpec] {
            [MailFilterSpec(accountId: accountId, id: "f-\(accountId)", from: "x@y.com",
                            removeLabelIds: ["INBOX"])]
        }
        func create(_ filter: MailFilterSpec, accountId: String) async throws {}
        func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws {
            if accountId == Account.migratedID {
                await entered.release()
                await gate.wait()
                throw EditFailed()
            }
        }
        func delete(id: String, accountId: String) async throws {}
    }

    /// `create` sends the SPEC's own account, not the model's current pick (GRE-511 final review item
    /// 3, matching `save`/`delete` below): the pane stamps a filter being composed with the account its
    /// New Filter sheet was opened for (`FilterSettingsPane`), which can differ from the picker's
    /// CURRENT account by the time the sheet's "Create" is pressed. A fixture where the two happen to
    /// match cannot see this parameter (CLAUDE.md); this one deliberately does not match.
    func testCreateSendsTheSpecsOwnAccountNotTheModelsCurrentPick() async throws {
        let filters = RecordingFilters()
        let m = FilterSettingsModel(store: try await fixture(), filtering: filters, accountId: Account.migratedID)
        await m.load()
        await m.selectAccount(Self.second)   // the model's CURRENT pick is now "second"
        await m.create(MailFilterSpec(accountId: Account.migratedID, from: "a@x.com", removeLabelIds: ["INBOX"]))
        let creates = await filters.creates
        XCTAssertEqual(creates.map(\.accountId), [Account.migratedID], "the spec's own account, not the picker's current \"second\"")
    }

    /// A filter listed from B and saved after the picker moved to A goes back to B: `save` must send
    /// `spec.accountId` (the filter's own account), never the model's current one.
    ///
    /// `removeLabelIds: ["INBOX"]` (skip the Inbox) is needed for `isComplete`: a spec with a match but
    /// no action does nothing, and `save` refuses to send one (see `MailFilterSpec.isComplete`).
    func testEditingAFilterSavesToTheAccountItCameFrom() async throws {
        let filters = RecordingFilters(listed: [Self.second: [MailFilterSpec(accountId: Self.second, id: "f1",
                                                                             from: "x@y.com", removeLabelIds: ["INBOX"])]])
        let m = FilterSettingsModel(store: try await fixture(), filtering: filters, accountId: Self.second)
        await m.load()
        let spec = try XCTUnwrap(m.filters.first)
        await m.selectAccount(Account.migratedID)
        await m.save(spec)
        let edits = await filters.edits
        XCTAssertEqual(edits.map(\.accountId), [Self.second])
    }

    /// The same stale-result race as `testALateFetchForTheOldAccountDoesNotOverwriteANewerSwitch`, for
    /// filters: a `list(accountId:)` for the OLD account, still in flight when the picker moves on,
    /// must not land and overwrite what the newer pick already applied.
    func testALateFilterFetchForTheOldAccountDoesNotOverwriteANewerSwitch() async throws {
        let filters = RecordingFilters(listed: [
            Account.migratedID: [MailFilterSpec(accountId: Account.migratedID, id: "fA", from: "a@x.com",
                                                removeLabelIds: ["INBOX"])],
            Self.second: [MailFilterSpec(accountId: Self.second, id: "fB", from: "b@x.com",
                                         removeLabelIds: ["INBOX"])],
        ])
        let m = FilterSettingsModel(store: try await fixture(), filtering: filters, accountId: Account.migratedID)
        await m.load()

        await filters.gate(Account.migratedID)
        let stale = Task { await m.load() }
        await Task.yield()   // give it a chance to reach the gate before the switch below runs

        await m.selectAccount(Self.second)
        XCTAssertEqual(m.accountId, Self.second)
        XCTAssertEqual(m.filters.map(\.id), ["fB"])

        await filters.release()
        _ = await stale.value

        XCTAssertEqual(m.accountId, Self.second)
        XCTAssertEqual(m.filters.map(\.id), ["fB"])
    }

    /// The same "trailing reload targets the requested account, not the adopted one" fix as
    /// `testAWritesTrailingReloadTargetsTheRequestedAccountNotTheAdoptedOne`, for filters -- realistic
    /// here specifically because BOTH `load()` and `selectAccount`'s own fetch are real network calls,
    /// so either can plausibly still be in flight when the other's write-triggered reload runs.
    func testAFiltersTrailingReloadTargetsTheRequestedAccountNotTheAdoptedOne() async throws {
        let filters = RecordingFilters(listed: [
            Account.migratedID: [MailFilterSpec(accountId: Account.migratedID, id: "fA", from: "a@x.com",
                                                removeLabelIds: ["INBOX"])],
            Self.second: [MailFilterSpec(accountId: Self.second, id: "fB", from: "b@x.com",
                                         removeLabelIds: ["INBOX"])],
        ])
        let m = FilterSettingsModel(store: try await fixture(), filtering: filters, accountId: Account.migratedID)
        await m.load()

        await filters.gate(Self.second)
        let select = Task { await m.selectAccount(Self.second) }
        await Task.yield()   // let it reach the gate; requestedAccountId is already "second"

        // GRE-511 final review item 8: same reasoning as the labels version above -- without this,
        // a scheduling accident that let `select` finish before `load()` ran would still pass without
        // ever racing anything.
        XCTAssertEqual(m.accountId, Account.migratedID, "the switch must still be pending before load() races it")

        await m.load()   // stands in for a write's trailing reload while the switch is still pending

        await filters.release()
        _ = await select.value

        XCTAssertEqual(m.accountId, Self.second)
        XCTAssertEqual(m.filters.map(\.id), ["fB"])
    }

    func testAFiltersLabelNamesAreItsOwnAccounts() async throws {
        let m = FilterSettingsModel(store: try await fixture(), filtering: RecordingFilters(listed: [:]),
                                    accountId: Self.second)
        await m.load()
        XCTAssertEqual(m.labelNames["Label_3"], "Receipts")
    }

    /// GRE-511 final review item 1: a fetch that fails for a NEWLY picked account must not leave the
    /// OLD account's filters on screen under the new account's picker and label names. Before the fix,
    /// `reload(for:)` still adopted `accountId = B` and B's `labelNames` on a failed fetch but left
    /// `filters` holding A's stale list, so the pane showed A's filters captioned with B's labels under
    /// a picker reading B.
    func testAFailedFetchForANewAccountDoesNotLeaveTheOldAccountsFiltersOnScreen() async throws {
        let filters = RecordingFilters(
            listed: [Account.migratedID: [MailFilterSpec(accountId: Account.migratedID, id: "fA",
                                                          from: "a@x.com", removeLabelIds: ["INBOX"])]],
            throwingAccounts: [Self.second])
        let m = FilterSettingsModel(store: try await fixture(), filtering: filters, accountId: Account.migratedID)
        await m.load()
        XCTAssertEqual(m.filters.map(\.id), ["fA"])

        await m.selectAccount(Self.second)

        // The picker, the list and the label names must all agree on ONE account: B.
        XCTAssertEqual(m.accountId, Self.second)
        XCTAssertEqual(m.labelNames["Label_3"], "Receipts", "B's own label, not A's")
        XCTAssertNotNil(m.error)
        XCTAssertTrue(m.filters.isEmpty, "must not show A's filter under B's picker and label names")
    }

    /// A save that fails must keep its error visible even though `write` reloads afterwards and that
    /// reload succeeds (GRE-514): `apply`'s own `error = nil` on a successful fetch used to overwrite
    /// whatever `write`'s catch had just set, so a failed save looked like nothing had gone wrong the
    /// instant the trailing reload came back clean.
    func testAFailedSaveKeepsItsErrorAfterTheReload() async throws {
        let m = FilterSettingsModel(store: try await fixture(), filtering: FailingEdit(), accountId: Self.second)
        await m.load()
        let spec = try XCTUnwrap(m.filters.first)
        await m.save(spec)
        XCTAssertNotNil(m.error, "the save failed; its error must survive the trailing reload")
        // GRE-514 final review item 1: a write failure offers no list-Retry -- pressing it would just
        // re-list, and a list that then succeeds would clear this error and read as "fixed" when the
        // save itself was never retried at all.
        XCTAssertEqual(m.errorSource, .write, "a write failure must not read as a list failure")
    }

    /// A failed list must not claim "no filters yet" (GRE-514): `hasLoaded` was already true the moment
    /// the fetch returned, so the old `model.filters.isEmpty` empty-state check could not tell "the list
    /// really is empty" from "the list was never successfully read." `retry()` reloads the same account
    /// and, once the double stops throwing, clears the error and shows the recovered list.
    func testAFailedListOffersRetryAndDoesNotClaimThereAreNoFilters() async throws {
        let filters = ThrowingThenSucceedingList()
        let m = FilterSettingsModel(store: try await fixture(), filtering: filters, accountId: Self.second)
        await m.load()
        XCTAssertNotNil(m.error)
        XCTAssertFalse(m.showsEmptyState, "a list that was never read must not say there are no filters")
        // GRE-514 final review item 1: a list failure, unlike a write failure, is exactly what Retry is
        // for.
        XCTAssertEqual(m.errorSource, .list)
        await m.retry()
        XCTAssertNil(m.error)
        XCTAssertNil(m.errorSource)
        XCTAssertFalse(m.filters.isEmpty)
    }

    /// The picker is not disabled while a write is in flight (GRE-514 fix round 1, controller finding):
    /// a save on A fails and its OWN trailing reload is still gated open when `selectAccount(B)` runs to
    /// completion and wins. The write's `error` must not land on top of B once it is released -- neither
    /// reverting the picker to A nor stamping A's failure under B's own (successful) state.
    func testASupersededWritesTrailingReloadDoesNotClobberANewerSwitch() async throws {
        let filters = GatedEditFailure()
        let m = FilterSettingsModel(store: try await fixture(), filtering: filters, accountId: Account.migratedID)
        await m.load()
        let spec = try XCTUnwrap(m.filters.first)

        let save = Task { await m.save(spec) }
        await filters.waitUntilEditEntered()   // a positive signal `edit()` is genuinely gated, not a guess

        // The switch runs to completion here, entirely on its own: `save`'s edit() call is confirmed
        // still gated (nothing else is competing with this `await`), so this is not a race.
        await m.selectAccount(Self.second)
        XCTAssertEqual(m.accountId, Self.second)
        XCTAssertNil(m.error, "B's own list succeeded; nothing from A's still-pending save may show here yet")

        await filters.release()
        _ = await save.value

        XCTAssertEqual(m.accountId, Self.second, "the superseded write must not revert the picker to A")
        XCTAssertNil(m.error, "A's failed save must not clobber B's state once the picker has moved on")
    }

    /// The rule (GRE-512 spec 3.5): the error source is `.list` whenever the filters on screen did not
    /// come from a successful list. The list fails first, so `errorSource` is already `.list`; a save
    /// attempt then fails, and its own trailing reload (still against the same broken `list`) fails
    /// too -- the pane still has no filters it can vouch for, so Retry (which re-lists) must stay
    /// offered rather than being hidden behind the write's own error.
    func testADoubleFailureKeepsListAsTheErrorSourceSoRetryStillShows() async throws {
        let m = FilterSettingsModel(store: try await fixture(), filtering: FailingListAndEdit(),
                                    accountId: Account.migratedID)
        await m.load()
        XCTAssertEqual(m.errorSource, .list, "the list itself failed")

        await m.save(MailFilterSpec(accountId: Account.migratedID, id: "f1", from: "a@x.com",
                                    removeLabelIds: ["INBOX"]))

        XCTAssertEqual(m.errorSource, .list,
                       "the filters on screen still did not come from a successful list")
    }

    // MARK: one account

    func testOneAccountHasNoPicker() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        let m = LabelSettingsModel(store: s, accountId: Account.migratedID)
        await m.load()
        XCTAssertEqual(m.accounts.count, 1, "the pane shows the picker only when there are two or more")
    }
}

import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-513: the label Rename and Delete dialogs are owned by the COORDINATOR (the `draftPendingTrash`
/// pattern), not a view's `@State`, and are hosted on the always-mounted root view rather than on
/// `SidebarView`. Neither can be stranded any more: collapsing the sidebar cannot unmount a dialog it no
/// longer owns, and a label that vanishes out from under an open dialog (sync, or Gmail web) is DERIVED
/// away the same way `draftPendingTrash` already handles a draft that leaves the reading pane.
@MainActor
final class LabelDialogTests: XCTestCase {
    static let second = "second"
    let receipts = UserLabel(account: LabelDialogTests.second, labelID: "Label_3", name: "Receipts")

    /// Both accounts already set up (GRE-384), unlike `LabelCollisionTests.fixture()`: these tests
    /// check `isModalPresented` is FALSE at rest, and a pending Account Added sheet would already make
    /// that true for a reason unrelated to what is under test here.
    private func fixture() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com",
                                          sortIndex: 0, setupCompletedAt: Date(timeIntervalSince1970: 1)))
        try await s.upsertAccount(Account(id: Self.second, email: "work@example.com",
                                          sortIndex: 1, setupCompletedAt: Date(timeIntervalSince1970: 1)))
        try await s.upsertLabels([Label(id: "Label_3", name: "Receipts", type: "user", accountId: Self.second)])
        return s
    }

    private func coordinator(_ store: MailStore) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()
        XCTAssertFalse(c.isModalPresented, "fixture must start at rest")
        return c
    }

    /// Both accounts hold a `Label_3` (the same shape `LabelCollisionTests` uses, for the same reason
    /// -- CLAUDE.md: "a fixture matching the default cannot see the parameter"). `labelPendingRename`/
    /// `labelPendingDelete` match on `UserLabel.id`, which is (account, label id); the single-account
    /// fixture above cannot tell that apart from a derivation that dropped the account and matched on
    /// the bare Gmail id alone, since there was only ever one "Label_3" for a bare-id match to find.
    private func twoAccountFixture() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com",
                                          sortIndex: 0, setupCompletedAt: Date(timeIntervalSince1970: 1)))
        try await s.upsertAccount(Account(id: Self.second, email: "work@example.com",
                                          sortIndex: 1, setupCompletedAt: Date(timeIntervalSince1970: 1)))
        try await s.upsertLabels([
            Label(id: "Label_3", name: "Travel", type: "user", accountId: Account.migratedID),
            Label(id: "Label_3", name: "Receipts", type: "user", accountId: Self.second),
        ])
        return s
    }

    func testRenameAndDeleteDialogsJoinTheModalGate() async throws {
        let c = await coordinator(try await fixture())
        XCTAssertFalse(c.isModalPresented)
        c.requestRenameLabel(receipts)
        XCTAssertTrue(c.isModalPresented)
        c.cancelRenameLabel()
        XCTAssertFalse(c.isModalPresented)
        c.requestDeleteLabel(receipts)
        XCTAssertTrue(c.isModalPresented)
        c.cancelDeleteLabel()
        XCTAssertFalse(c.isModalPresented)
    }

    /// A label deleted (by sync, or in Gmail web) while its Rename dialog is open must not leave the
    /// dialog up with nothing real behind it, and must not hold the menus disabled forever.
    func testARenameForALabelThatNoLongerExistsIsNotPresented() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        c.requestRenameLabel(receipts)
        try await s.deleteLabel(id: receipts.labelID, accountId: receipts.account)
        await c.sidebar.load(accounts: c.scopedAccounts)   // the real sidebar reload
        XCTAssertNil(c.labelPendingRename, "a dialog for a label that is gone must not stay up")
        XCTAssertFalse(c.isModalPresented, "and must not hold the menus")
    }

    /// The same derivation for the Delete confirmation.
    func testADeleteForALabelThatNoLongerExistsIsNotPresented() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        c.requestDeleteLabel(receipts)
        try await s.deleteLabel(id: receipts.labelID, accountId: receipts.account)
        await c.sidebar.load(accounts: c.scopedAccounts)
        XCTAssertNil(c.labelPendingDelete, "a dialog for a label that is gone must not stay up")
        XCTAssertFalse(c.isModalPresented, "and must not hold the menus")
    }

    /// GRE-513 fix round 1: a label the derivation has already hidden must not be able to come back.
    /// `sidebar.userLabels.contains` makes `labelPendingRename`/`labelPendingDelete` read as nil the
    /// moment a label leaves, but nothing calls the CANCEL methods when that happens on its own (there
    /// is no view; SwiftUI would only call a binding's `set` for an interactive dismissal, and the
    /// derivation going nil is not that). Left uncleared, the STORED id is still sitting there, so the
    /// exact same (account, id) reappearing on a LATER reload -- a failed read that empties
    /// `sidebar.userLabels` and then a real one repopulates it; an account removed and re-added in
    /// Settings -- would make the derivation start matching again and silently re-present the Rename
    /// sheet, or the destructive Delete confirmation, with no user action in between.
    func testAReappearingLabelDoesNotResurrectAClearedPendingDialog() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        c.requestRenameLabel(receipts)
        c.requestDeleteLabel(receipts)
        try await s.deleteLabel(id: receipts.labelID, accountId: receipts.account)
        await c.refreshAfterLabelSetChange()   // the coordinator's own reload, reaching loadSidebar()
        XCTAssertNil(c.labelPendingRename)
        XCTAssertNil(c.labelPendingDelete)
        // The SAME (account, id) comes back -- a flaky read recovering, or the account re-added.
        try await s.upsertLabels([Label(id: receipts.labelID, name: receipts.name, type: "user",
                                        accountId: receipts.account)])
        await c.refreshAfterLabelSetChange()
        XCTAssertNil(c.labelPendingRename, "a reappearing label must not resurrect a cleared Rename")
        XCTAssertNil(c.labelPendingDelete, "nor a cleared Delete confirmation")
        XCTAssertFalse(c.isModalPresented)
    }

    /// Renaming a label through the write path clears the pending state, the same way `trashDraft`
    /// clears `storedDraftPendingTrash` even though the sheet's own dismissal usually beats it there.
    func testRenamingClearsThePendingState() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        c.requestRenameLabel(receipts)
        await c.renameLabel(receipts, to: "Bills")
        XCTAssertNil(c.labelPendingRename)
        XCTAssertFalse(c.isModalPresented)
    }

    /// The same for the write path behind the Delete confirmation.
    func testDeletingClearsThePendingState() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        c.requestDeleteLabel(receipts)
        await c.deleteLabel(receipts)
        XCTAssertNil(c.labelPendingDelete)
        XCTAssertFalse(c.isModalPresented)
    }

    /// GRE-511 final review item 3: the derivation must match on the FULL `UserLabel.id` (account +
    /// label id), not the bare Gmail id. A's OWN "Label_3" (Travel) is deleted while its Rename is
    /// pending; B's same-id "Label_3" (Receipts) is untouched. A derivation keyed by the bare id alone
    /// would still find "Label_3" sitting in `sidebar.userLabels` -- B's -- and wrongly keep A's Rename
    /// presented for a label that is actually gone.
    func testARenameForALabelDeletedInOneAccountIsNotConfusedWithTheSameIdInAnother() async throws {
        let s = try await twoAccountFixture()
        let c = await coordinator(s)
        let travel = UserLabel(account: Account.migratedID, labelID: "Label_3", name: "Travel")
        c.requestRenameLabel(travel)
        try await s.deleteLabel(id: travel.labelID, accountId: travel.account)
        await c.sidebar.load(accounts: c.scopedAccounts)
        XCTAssertNil(c.labelPendingRename, "A's own Label_3 is gone; its Rename must not stay presented")
        XCTAssertTrue(c.sidebar.userLabels.contains(where: { $0.id == receipts.id }),
                     "B's same-id Label_3 must be untouched -- a bare-id match would let it keep A's dialog up")
    }

    /// The same, for the Delete confirmation.
    func testADeleteForALabelDeletedInOneAccountIsNotConfusedWithTheSameIdInAnother() async throws {
        let s = try await twoAccountFixture()
        let c = await coordinator(s)
        let travel = UserLabel(account: Account.migratedID, labelID: "Label_3", name: "Travel")
        c.requestDeleteLabel(travel)
        try await s.deleteLabel(id: travel.labelID, accountId: travel.account)
        await c.sidebar.load(accounts: c.scopedAccounts)
        XCTAssertNil(c.labelPendingDelete, "A's own Label_3 is gone; its Delete confirmation must not stay presented")
        XCTAssertTrue(c.sidebar.userLabels.contains(where: { $0.id == receipts.id }),
                     "B's same-id Label_3 must be untouched -- a bare-id match would let it keep A's dialog up")
    }
}

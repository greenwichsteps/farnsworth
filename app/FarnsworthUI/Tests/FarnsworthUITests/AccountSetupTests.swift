import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI
import MailStore

/// GRE-384: the Account Added sheet's model, and the mailbox window presenting it.
@MainActor
final class AccountSetupTests: XCTestCase {
    /// Two accounts with addresses; `setUp` names those whose sheet was already confirmed.
    private func store(setUp: Set<String>) async throws -> MailStore {
        let s = try MailStore()
        for (index, id) in [Account.migratedID, "second"].enumerated() {
            try await s.upsertAccount(Account(id: id, email: "\(id)@x.com", sortIndex: index,
                                              setupCompletedAt: setUp.contains(id) ? Date(timeIntervalSince1970: 1) : nil))
            try await s.upsertLabels(["INBOX", "CATEGORY_SOCIAL"].map {
                Label(id: $0, name: $0, type: "system", accountId: id)
            })
        }
        return s
    }

    private func coordinator(_ s: MailStore) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        return c
    }

    func testTheSheetStartsFromTheAccountsStoredChoices() {
        let plain = AccountSetupModel(account: Account(id: "second", email: "b@x.com"), purpose: .added)
        XCTAssertEqual(plain.nickname, "b@x.com", "the Description is prefilled with the address")
        XCTAssertFalse(plain.categorizedInbox)
        XCTAssertEqual(plain.splitCategories, Set(MailCategory.splittable))
        XCTAssertEqual(plain.title, "Account Added")
        XCTAssertEqual(plain.confirmTitle, "Continue")

        var named = Account(id: "second", email: "b@x.com")
        named.nickname = "Work"
        named.categorizedInbox = true
        named.splitCategories = [.forums]
        let editing = AccountSetupModel(account: named, purpose: .editing)
        XCTAssertEqual(editing.nickname, "Work")
        XCTAssertTrue(editing.categorizedInbox)
        XCTAssertEqual(editing.splitCategories, [.forums])
        XCTAssertEqual(editing.confirmTitle, "Done")
    }

    func testSavingWritesTheChoicesAndCompletesSetup() async throws {
        let s = try await store(setUp: [])
        let account = try await s.account(id: "second")
        let unwrapped = try XCTUnwrap(account)
        let model = AccountSetupModel(account: unwrapped, purpose: .added)
        model.nickname = "Personal"
        model.categorizedInbox = true
        model.setSplit(.updates, false)
        let saved = await model.save(to: s)
        XCTAssertTrue(saved)
        let stored = try await s.account(id: "second")
        XCTAssertEqual(stored?.nickname, "Personal")
        XCTAssertEqual(stored?.categorizedInbox, true)
        XCTAssertEqual(stored?.splitCategories, [.social, .promotions, .forums])
        XCTAssertNotNil(stored?.setupCompletedAt)
        let other = try await s.account(id: Account.migratedID)
        XCTAssertNil(other?.setupCompletedAt, "saving one account's sheet completed the other's")
    }

    func testPrimaryCannotBeSplitOut() {
        let model = AccountSetupModel(account: Account(id: "second", email: "b@x.com"), purpose: .added)
        model.setSplit(.primary, true)
        XCTAssertFalse(model.splitCategories.contains(.primary))
    }

    /// Review Focus 4: the sheet takes the keyboard, so it must gate the menu bar.
    func testStartOffersSetupForAnAccountThatHasNotHadIt() async throws {
        let s = try await store(setUp: [Account.migratedID])
        let c = await coordinator(s)
        XCTAssertEqual(c.accountSetup?.accountID, "second")
        XCTAssertEqual(c.accountSetup?.purpose, .added)
        XCTAssertTrue(c.isModalPresented, "menu accelerators would fire behind the Account Added sheet")
    }

    func testStartOffersNothingWhenEveryAccountIsSetUp() async throws {
        let s = try await store(setUp: [Account.migratedID, "second"])
        let c = await coordinator(s)
        XCTAssertNil(c.accountSetup)
        XCTAssertFalse(c.isModalPresented)
    }

    /// A bare store's `primary` row has no address yet; every real sign-in resolves one first.
    func testAnAccountWhoseAddressHasNotResolvedIsNotOffered() async throws {
        let s = try MailStore()
        let c = await coordinator(s)
        XCTAssertNil(c.accountSetup)
        XCTAssertFalse(c.isModalPresented)
    }

    func testContinuingSavesAppliesTheLayoutAndOffersTheNextAccount() async throws {
        let s = try await store(setUp: [])
        let c = await coordinator(s)
        let first = try XCTUnwrap(c.accountSetup)
        XCTAssertEqual(first.accountID, Account.migratedID)
        first.categorizedInbox = true

        await c.finishAccountSetup()

        let stored = try await s.account(id: Account.migratedID)
        XCTAssertEqual(stored?.categorizedInbox, true)
        let tabs = c.sidebar.sections.first { $0.id == "categories" }?.items ?? []
        XCTAssertTrue(tabs.contains(.category(.social)), "Continue did not apply the Categorized Inbox")
        XCTAssertEqual(c.accountSetup?.accountID, "second", "the next account waiting was not offered")

        await c.finishAccountSetup()
        XCTAssertNil(c.accountSetup)
        XCTAssertFalse(c.isModalPresented)
    }

    func testRemovingTheAccountWhoseSetupIsPendingWithdrawsIt() async throws {
        let s = try await store(setUp: [Account.migratedID])
        let c = await coordinator(s)
        XCTAssertEqual(c.accountSetup?.accountID, "second")
        try await s.removeAccount(id: "second")
        await c.accountSettingsChanged()
        XCTAssertNil(c.accountSetup)
    }

    /// Final review M3: `RootView` presents this sheet with `.sheet(item:)`, keyed on the model's `id`.
    /// Continue on the first account and the next account's sheet must carry a DIFFERENT identity, or
    /// SwiftUI treats the handoff as the same sheet and never re-presents it (the `isPresented`
    /// false-then-true defect: `accountSetup` non-nil, no sheet on screen, every accelerator dead).
    func testMovingToTheNextAccountChangesThePresentedIdentity() async throws {
        let s = try await store(setUp: [])
        let c = await coordinator(s)
        let first = try XCTUnwrap(c.accountSetup)
        XCTAssertEqual(first.id, Account.migratedID)

        await c.finishAccountSetup()

        let next = try XCTUnwrap(c.accountSetup)
        XCTAssertEqual(next.id, "second")
        XCTAssertNotEqual(next.id, first.id, "the handoff kept the presented identity, so the sheet would not re-present")
    }

    // MARK: Final review M2 -- one presenter per account

    /// M2(a): `start()` re-runs whenever `RootView` re-appears. If Settings has this account's sheet
    /// up, the mailbox must not put up a second one for it; it offers the next account owed instead.
    func testStartSkipsAnAccountWhoseSetupIsOpenInSettings() async throws {
        let s = try await store(setUp: [])
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        c.accountSetupInSettings(Account.migratedID)

        await c.start()

        XCTAssertEqual(c.accountSetup?.accountID, "second", "the mailbox presented the account Settings is setting up")
        // Settings closes without finishing: the next start offers that account again.
        c.accountSetupInSettings(nil)
        await c.finishAccountSetup()
        XCTAssertEqual(c.accountSetup?.accountID, Account.migratedID)
    }

    /// M2(a), the other order: the mailbox sheet was already up when Settings opened the same account.
    func testSettingsOpeningThePendingAccountWithdrawsTheMailboxSheet() async throws {
        let s = try await store(setUp: [Account.migratedID])
        let c = await coordinator(s)
        XCTAssertEqual(c.accountSetup?.accountID, "second")

        c.accountSetupInSettings(Account.migratedID)
        XCTAssertEqual(c.accountSetup?.accountID, "second", "a claim on a different account withdrew this one")
        c.accountSetupInSettings("second")

        XCTAssertNil(c.accountSetup)
        XCTAssertFalse(c.isModalPresented)
    }

    /// M2(b): setup completed in Settings while the mailbox's sheet for the same account was pending.
    /// Continue on the stale sheet would overwrite the choices just made there.
    func testSetupCompletedElsewhereWithdrawsThePendingSheet() async throws {
        let s = try await store(setUp: [Account.migratedID])
        let c = await coordinator(s)
        XCTAssertEqual(c.accountSetup?.accountID, "second")

        try await s.saveAccountSetup(id: "second", nickname: "Work", categorizedInbox: true,
                                     splitCategories: [.social], completedAt: Date())
        await c.accountSettingsChanged()

        XCTAssertNil(c.accountSetup, "a sheet for an account already set up stayed pending")
    }

    /// M2(b), two accounts: completing ANOTHER account's setup leaves this one's sheet, and its draft.
    func testSetupCompletedForAnotherAccountKeepsThePendingSheet() async throws {
        let s = try await store(setUp: [])
        let c = await coordinator(s)
        let pending = try XCTUnwrap(c.accountSetup)
        XCTAssertEqual(pending.accountID, Account.migratedID)
        pending.nickname = "Typed"

        try await s.saveAccountSetup(id: "second", nickname: nil, categorizedInbox: false,
                                     splitCategories: [], completedAt: Date())
        await c.accountSettingsChanged()

        XCTAssertTrue(c.accountSetup === pending)
        XCTAssertEqual(c.accountSetup?.nickname, "Typed")
    }

    /// `start()` runs more than once per window (`SessionModel.enterData`, then `RootView`'s `.task`,
    /// which re-runs on re-appearance). A second run must not replace the sheet already up: that would
    /// discard what the user typed and swap the model under a sheet on screen.
    func testPresentingAgainKeepsThePendingSheetAndItsDraft() async throws {
        let s = try await store(setUp: [])
        let c = await coordinator(s)
        let first = try XCTUnwrap(c.accountSetup)
        first.nickname = "Typed before the second start"
        first.categorizedInbox = true

        await c.start()
        await c.presentNextAccountSetup()
        await c.presentNextAccountSetup()

        XCTAssertTrue(c.accountSetup === first, "a second presentation replaced the pending sheet")
        XCTAssertEqual(c.accountSetup?.nickname, "Typed before the second start")
        XCTAssertEqual(c.accountSetup?.categorizedInbox, true)
        XCTAssertEqual(c.accountSetup?.accountID, Account.migratedID, "exactly one sheet, the first owed")
    }

    /// The sheet is 420pt wide and holds a free-length address and nickname. Neither may push the
    /// sheet past its own width (the GRE-483 failure: a view refusing to compress).
    func testALongAddressAndNicknameStayInsideTheSheet() throws {
        let long = String(repeating: "averyveryverylongname", count: 6) + "@"
            + String(repeating: "subdomain.", count: 6) + "example.com"
        var account = Account(id: "second", email: long)
        account.nickname = String(repeating: "A nickname nobody would ever type ", count: 5)
        let model = AccountSetupModel(account: account, purpose: .added)
        let sheet = AccountSetupSheet(model: model, onConfirm: {}, onCancel: nil)
            .environment(\.palette, Palette.light)

        let slack: CGFloat = 300
        let width = AccountSetupSheet.width
        let framed = HStack(spacing: 0) {
            sheet.frame(width: width, alignment: .leading)
            Spacer(minLength: 0)
        }
        .frame(width: width + slack, alignment: .leading)
        let host = NSHostingView(rootView: framed)
        host.frame = NSRect(x: 0, y: 0, width: width + slack, height: max(host.fittingSize.height, 1))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let from = Int((width + 2) * CGFloat(rep.pixelsWide) / host.bounds.width)
        var ink = 0
        for y in 0 ..< rep.pixelsHigh {
            for x in from ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 {
                ink += 1
            }
        }
        XCTAssertEqual(ink, 0, "the Account Added sheet drew outside its \(width)pt width")
    }
}

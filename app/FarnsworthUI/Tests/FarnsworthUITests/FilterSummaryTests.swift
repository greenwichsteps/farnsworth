import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-203's UI half. The description and the action mapping are pure, so they are tested without a
/// network and without SwiftUI. `accountId: Account.migratedID` throughout: these tests are about the
/// pure spec logic, not about which account a filter belongs to (GRE-511 Task 2 added the field).
final class FilterActionTests: XCTestCase {
    /// Gmail's filter actions ARE label writes, and getting the direction wrong is silent: "Skip the
    /// Inbox" REMOVES a label, "Star it" ADDS one.
    func testEachActionMapsToTheLabelGmailActuallyStores() {
        var spec = MailFilterSpec(accountId: Account.migratedID)
        spec = FilterAction.skipInbox.set(true, in: spec)
        XCTAssertEqual(spec.removeLabelIds, ["INBOX"])
        XCTAssertTrue(spec.addLabelIds.isEmpty)

        spec = FilterAction.star.set(true, in: spec)
        XCTAssertEqual(spec.addLabelIds, ["STARRED"])
        XCTAssertEqual(spec.removeLabelIds, ["INBOX"], "turning one action on disturbed another")
    }

    /// The lists are never replaced wholesale, because a filter can apply a USER label and skip the
    /// Inbox at the same time — the common case, and the one Gmail's own UI produces.
    func testTurningAnActionOffLeavesEveryOtherLabelAlone() {
        var spec = MailFilterSpec(accountId: Account.migratedID, addLabelIds: ["Label_1", "STARRED"],
                                  removeLabelIds: ["INBOX", "UNREAD"])

        spec = FilterAction.star.set(false, in: spec)
        spec = FilterAction.markRead.set(false, in: spec)

        XCTAssertEqual(spec.addLabelIds, ["Label_1"])
        XCTAssertEqual(spec.removeLabelIds, ["INBOX"])
    }

    func testAnActionReadsItsOwnStateBack() {
        let spec = MailFilterSpec(accountId: Account.migratedID, addLabelIds: ["IMPORTANT"], removeLabelIds: ["SPAM"])
        XCTAssertTrue(FilterAction.markImportant.isOn(in: spec))
        XCTAssertTrue(FilterAction.neverSpam.isOn(in: spec))
        XCTAssertFalse(FilterAction.trash.isOn(in: spec))
    }

    /// Gmail refuses a filter with no criteria, and one with no action does nothing at all. Said here
    /// so Save can be honest rather than the user meeting a 400.
    func testAFilterNeedsBothSomethingToMatchAndSomethingToDo() {
        XCTAssertFalse(MailFilterSpec(accountId: Account.migratedID).isComplete)
        XCTAssertFalse(MailFilterSpec(accountId: Account.migratedID, from: "a@x.com").isComplete,
                       "matches but does nothing")
        XCTAssertFalse(MailFilterSpec(accountId: Account.migratedID, addLabelIds: ["L1"]).isComplete,
                       "does something but matches nothing")
        XCTAssertTrue(MailFilterSpec(accountId: Account.migratedID, from: "a@x.com", addLabelIds: ["L1"]).isComplete)
        XCTAssertTrue(MailFilterSpec(accountId: Account.migratedID, hasAttachment: true,
                                     removeLabelIds: ["INBOX"]).isComplete)
    }

    /// The same bargain the vacation responder strikes with its HTML body. A filter made in Gmail web
    /// can forward, match on size or exclude chats; dropping those on save would silently rewrite a
    /// filter the user did not mean to change.
    func testAFilterCarryingSettingsThisPaneCannotEditSaysSo() {
        XCTAssertFalse(MailFilterSpec(accountId: Account.migratedID, from: "a@x.com").hasSettingsMadeInGmail)
        XCTAssertTrue(MailFilterSpec(accountId: Account.migratedID, forward: "other@x.com").hasSettingsMadeInGmail)
        XCTAssertTrue(MailFilterSpec(accountId: Account.migratedID, size: 1_000_000).hasSettingsMadeInGmail)
        XCTAssertTrue(MailFilterSpec(accountId: Account.migratedID, excludeChats: true).hasSettingsMadeInGmail)
    }
}

final class FilterSummaryTests: XCTestCase {
    private let names = ["Label_1": "Mercury", "Label_2": "Apollo"]

    func testAFilterReadsAsASentence() {
        let spec = MailFilterSpec(accountId: Account.migratedID, from: "lee@x.com", addLabelIds: ["Label_1"],
                                  removeLabelIds: ["INBOX"])
        XCTAssertEqual(FilterSummary.describe(spec, labelNames: names),
                       "Mail from lee@x.com → skip the inbox and apply Mercury")
    }

    func testSeveralCriteriaAreListedReadably() {
        let spec = MailFilterSpec(accountId: Account.migratedID, from: "lee@x.com", subject: "invoice",
                                  hasAttachment: true, addLabelIds: ["Label_1"])
        XCTAssertEqual(FilterSummary.matches(spec),
                       "Mail from lee@x.com, subject invoice and with an attachment")
    }

    /// An id is not something anyone recognises, and a label deleted since the filter was made
    /// resolves to nothing — named as missing rather than shown raw.
    func testALabelDeletedSinceTheFilterWasMadeIsNamedAsMissing() {
        let spec = MailFilterSpec(accountId: Account.migratedID, from: "a@x.com", addLabelIds: ["Label_9"])
        XCTAssertEqual(FilterSummary.does(spec, labelNames: names),
                       "apply a label that no longer exists")
    }

    func testAHalfBuiltFilterDescribesItselfRatherThanShowingNothing() {
        XCTAssertEqual(FilterSummary.matches(MailFilterSpec(accountId: Account.migratedID)), "Every message")
        XCTAssertEqual(FilterSummary.does(MailFilterSpec(accountId: Account.migratedID), labelNames: [:]),
                       "does nothing yet")
    }

    func testForwardingIsDescribedEvenThoughThisPaneCannotEditIt() {
        let spec = MailFilterSpec(accountId: Account.migratedID, from: "a@x.com", forward: "other@x.com")
        XCTAssertEqual(FilterSummary.does(spec, labelNames: [:]), "forward it to other@x.com")
    }
}

/// Report 10 finding 3 (2026-12-18 review): filters made in Gmail's own form.
final class FiltersMadeInGmailTests: XCTestCase {
    private let names = ["Label_1": "Receipts", "Label_2": "Travel", "Label_3": "Archive"]
    private func spec(adds: [String] = [], removes: [String] = []) -> MailFilterSpec {
        MailFilterSpec(accountId: Account.migratedID, id: "f1", from: "a@x.com",
                       addLabelIds: adds, removeLabelIds: removes)
    }

    func testACategoryIsNamed() {
        for (id, name) in [("CATEGORY_PERSONAL", "Primary"), ("CATEGORY_SOCIAL", "Social"),
                           ("CATEGORY_PROMOTIONS", "Promotions"), ("CATEGORY_UPDATES", "Updates"),
                           ("CATEGORY_FORUMS", "Forums")] {
            XCTAssertEqual(FilterSummary.does(spec(adds: [id]), labelNames: names), "categorize it as \(name)")
        }
    }

    func testNeverImportantIsNotNothing() {
        XCTAssertEqual(FilterSummary.does(spec(removes: ["IMPORTANT"]), labelNames: names),
                       "never mark it as important")
    }

    func testAFilterWeCannotReadIsNotCalledEmpty() {
        var s = spec(); s.unreproducible = ["sendTemplate"]
        XCTAssertEqual(FilterSummary.does(s, labelNames: names), "does something Farnsworth can't show")
    }

    func testAFilterOnSizeAloneDoesNotClaimEveryMessage() {
        let s = MailFilterSpec(accountId: Account.migratedID, addLabelIds: ["Label_1"],
                               size: 5 << 20, sizeComparison: "larger")
        XCTAssertEqual(FilterSummary.matches(s), "Mail larger than 5 MB")
        XCTAssertTrue(s.isComplete)
    }

    /// The live rewrite: the editor shows one label, and changing it dropped the category and any second
    /// label from the filter that replaced the original on Gmail.
    func testChangingTheLabelKeepsEverythingElseTheFilterDoes() {
        let s = spec(adds: ["STARRED", "Label_1", "CATEGORY_UPDATES", "Label_3", "SPAM"], removes: ["IMPORTANT", "INBOX"])
        XCTAssertEqual(s.appliedLabelId, "Label_1")
        let changed = s.settingAppliedLabel("Label_2")
        XCTAssertEqual(changed.appliedLabelId, "Label_2")
        XCTAssertEqual(Set(changed.addLabelIds), ["STARRED", "Label_2", "CATEGORY_UPDATES", "Label_3", "SPAM"])
        XCTAssertEqual(changed.removeLabelIds, ["IMPORTANT", "INBOX"])
        XCTAssertEqual(Set(s.settingAppliedLabel(nil).addLabelIds), ["STARRED", "CATEGORY_UPDATES", "Label_3", "SPAM"])
    }

    func testPickingALabelTheFilterAlreadyAppliesDoesNotListItTwice() {
        XCTAssertEqual(spec(adds: ["Label_1", "Label_3"]).settingAppliedLabel("Label_3").addLabelIds, ["Label_3"])
    }

    func testACategoryIsNotOfferedAsTheAppliedLabel() {
        XCTAssertNil(spec(adds: ["CATEGORY_UPDATES"]).appliedLabelId)
    }

    func testTheRowSaysWhenAFilterHasMoreThanTheEditorShows() {
        XCTAssertTrue(spec(adds: ["CATEGORY_UPDATES"]).hasSettingsMadeInGmail)
        XCTAssertTrue(spec(adds: ["Label_1", "Label_2"]).hasSettingsMadeInGmail)
        XCTAssertTrue(spec(removes: ["IMPORTANT"]).hasSettingsMadeInGmail)
        XCTAssertFalse(spec(adds: ["Label_1", "STARRED"], removes: ["INBOX", "UNREAD", "SPAM"]).hasSettingsMadeInGmail)
    }

    func testAlwaysImportantReplacesNeverImportant() {
        let s = FilterAction.markImportant.set(true, in: spec(removes: ["IMPORTANT", "INBOX"]))
        XCTAssertEqual(s.addLabelIds, ["IMPORTANT"])
        XCTAssertEqual(s.removeLabelIds, ["INBOX"])
    }
}

@MainActor
final class FilterSettingsModelTests: XCTestCase {
    private final class FakeFilters: FilterManaging, @unchecked Sendable {
        var stored: [MailFilterSpec] = []
        var created: [MailFilterSpec] = []
        var edited: [(String, MailFilterSpec)] = []
        var deleted: [String] = []
        /// Every account a seam call carried, in call order (GRE-511 Task 2).
        var accountIds: [String] = []
        var thrown: Error?
        struct Refused: LocalizedError { var errorDescription: String? { "Gmail said no." } }

        func list(accountId: String) async throws -> [MailFilterSpec] {
            accountIds.append(accountId)
            if let thrown { throw thrown }
            return stored
        }
        func create(_ filter: MailFilterSpec, accountId: String) async throws {
            accountIds.append(accountId)
            if let thrown { throw thrown }
            created.append(filter)
            stored.append(MailFilterSpec(accountId: accountId, id: "f\(stored.count + 1)", from: filter.from,
                                         addLabelIds: filter.addLabelIds))
        }
        func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws {
            accountIds.append(accountId)
            if let thrown { throw thrown }
            edited.append((id, filter))
            stored.removeAll { $0.id == id }
            // Gmail has no update endpoint, so an edit comes back with a DIFFERENT id.
            stored.append(MailFilterSpec(accountId: accountId, id: "\(id)-new", from: filter.from))
        }
        func delete(id: String, accountId: String) async throws {
            accountIds.append(accountId)
            if let thrown { throw thrown }
            deleted.append(id); stored.removeAll { $0.id == id }
        }
    }

    private func model(_ fake: FakeFilters, accountId: String = Account.migratedID) async throws -> FilterSettingsModel {
        let store = try MailStore()
        try await store.upsertLabels([Label(id: "L1", name: "Mercury", type: "user"),
                                      Label(id: "INBOX", name: "Inbox", type: "system")])
        let m = FilterSettingsModel(store: store, filtering: fake, accountId: accountId)
        await m.load()
        return m
    }

    func testLoadingBringsBackFiltersAndTheUserLabelNamesToDescribeThem() async throws {
        let fake = FakeFilters()
        fake.stored = [MailFilterSpec(accountId: Account.migratedID, id: "f1", from: "a@x.com", addLabelIds: ["L1"])]
        let m = try await model(fake)

        XCTAssertEqual(m.filters.count, 1)
        XCTAssertEqual(m.labelNames, ["L1": "Mercury"], "system labels are not filter destinations")
        XCTAssertTrue(m.hasLoaded)
    }

    /// Every seam call must carry the model's own account, not a default -- GRE-511 Task 2.
    func testEveryWriteCarriesTheModelsAccount() async throws {
        let fake = FakeFilters()
        let m = try await model(fake, accountId: "second")

        await m.create(MailFilterSpec(accountId: "second", from: "a@x.com", addLabelIds: ["L1"]))
        var spec = try XCTUnwrap(m.filters.first)
        spec.from = "b@x.com"
        await m.save(spec)
        await m.delete(try XCTUnwrap(m.filters.first))

        XCTAssertEqual(Set(fake.accountIds), ["second"])
    }

    /// Gmail refuses a filter with no criteria and one with no action does nothing, so neither is
    /// sent. The pane disables Save too, but the model must not depend on the view for that.
    func testAnIncompleteFilterIsNeverSent() async throws {
        let fake = FakeFilters()
        let m = try await model(fake)

        await m.create(MailFilterSpec(accountId: Account.migratedID, from: "a@x.com"))       // matches, does nothing
        await m.create(MailFilterSpec(accountId: Account.migratedID, addLabelIds: ["L1"]))   // does something, matches nothing

        XCTAssertTrue(fake.created.isEmpty)
    }

    func testCreatingAndDeletingReachTheSeamAndRefreshTheList() async throws {
        let fake = FakeFilters()
        let m = try await model(fake)

        await m.create(MailFilterSpec(accountId: Account.migratedID, from: "a@x.com", addLabelIds: ["L1"]))
        XCTAssertEqual(m.filters.count, 1)

        await m.delete(try XCTUnwrap(m.filters.first))
        XCTAssertEqual(fake.deleted.count, 1)
        XCTAssertTrue(m.filters.isEmpty)
    }

    /// The reason every write re-lists rather than mutating the array. Gmail has no update endpoint,
    /// so the foundation creates the replacement and deletes the old id -- the filter comes back with
    /// a DIFFERENT id, and a local edit would leave the pane holding one Gmail no longer has.
    func testAnEditRefreshesBecauseTheFilterComesBackWithANewID() async throws {
        let fake = FakeFilters()
        fake.stored = [MailFilterSpec(accountId: Account.migratedID, id: "f1", from: "a@x.com", addLabelIds: ["L1"])]
        let m = try await model(fake)

        var spec = try XCTUnwrap(m.filters.first)
        spec.from = "b@x.com"
        await m.save(spec)

        XCTAssertEqual(fake.edited.first?.0, "f1")
        XCTAssertEqual(m.filters.first?.id, "f1-new")
    }

    func testAFailureIsSurfacedAndClearedByTheNextSuccess() async throws {
        let fake = FakeFilters()
        let m = try await model(fake)
        fake.thrown = FakeFilters.Refused()

        await m.create(MailFilterSpec(accountId: Account.migratedID, from: "a@x.com", addLabelIds: ["L1"]))
        XCTAssertEqual(m.error, "Gmail said no.")

        fake.thrown = nil
        await m.create(MailFilterSpec(accountId: Account.migratedID, from: "a@x.com", addLabelIds: ["L1"]))
        XCTAssertNil(m.error)
    }
}

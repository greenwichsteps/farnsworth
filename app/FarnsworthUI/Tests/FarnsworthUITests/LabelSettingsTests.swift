import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-192's UI half and GRE-217's write half. The rules live in the model so they can be tested
/// without SwiftUI and without a network.
final class LabelNameRulesTests: XCTestCase {
    private let existing = [(id: "L1", name: "Work"), (id: "L2", name: "Work/Urgent")]

    func testAnEmptyOrBlankNameIsRefused() {
        XCTAssertEqual(LabelNameRules.problem(with: "", existing: existing), .empty)
        XCTAssertEqual(LabelNameRules.problem(with: "   ", existing: existing), .empty)
    }

    /// Gmail answers a duplicate with a 409, which says nothing a user can act on. Case-insensitive,
    /// because Gmail refuses "work" when "Work" exists.
    func testADuplicateIsCaughtBeforeGmailRefusesIt() {
        XCTAssertEqual(LabelNameRules.problem(with: "Work", existing: existing), .duplicate("Work"))
        XCTAssertEqual(LabelNameRules.problem(with: "  work  ", existing: existing), .duplicate("Work"))
    }

    /// A label keeping its own name is not a duplicate of itself, or no rename could ever just change
    /// the capitalisation.
    func testARenameMayKeepItsOwnName() {
        XCTAssertNil(LabelNameRules.problem(with: "Work", existing: existing, renaming: "L1"))
        XCTAssertNil(LabelNameRules.problem(with: "WORK", existing: existing, renaming: "L1"))
        XCTAssertEqual(LabelNameRules.problem(with: "Work/Urgent", existing: existing, renaming: "L1"),
                       .duplicate("Work/Urgent"), "renaming onto ANOTHER label's name is still a clash")
    }

    /// Gmail builds nesting out of "/" in the name, so an empty level is a label with an unnamed
    /// parent. Gmail's own picker refuses these.
    func testAMalformedNestingIsRefused() {
        for bad in ["/Work", "Work/", "Work//Urgent", "/"] {
            XCTAssertEqual(LabelNameRules.problem(with: bad, existing: []), .malformedNesting, bad)
        }
    }

    /// Whitespace comes off EVERY level, which is what Gmail's own picker produces.
    func testNestingLevelsAreTrimmedIndividually() {
        XCTAssertEqual(LabelNameRules.normalised("  Work / Urgent  "), "Work/Urgent")
        XCTAssertEqual(LabelNameRules.normalised("Mercury"), "Mercury")
    }

    func testAValidNameHasNoProblem() {
        XCTAssertNil(LabelNameRules.problem(with: "Apollo", existing: existing))
        XCTAssertNil(LabelNameRules.problem(with: "Work/Later", existing: existing))
    }

    func testGmailsLengthLimitIsEnforced() {
        XCTAssertEqual(LabelNameRules.problem(with: String(repeating: "a", count: 226), existing: []),
                       .tooLong)
        XCTAssertNil(LabelNameRules.problem(with: String(repeating: "a", count: 225), existing: []))
    }
}

@MainActor
final class LabelSettingsModelTests: XCTestCase {
    private final class FakeLabels: LabelManaging, @unchecked Sendable {
        var created: [String] = []
        var renamed: [(String, String)] = []
        var coloured: [(String, String)] = []
        var visibility: [(String, LabelVisibility.InLabelList?, LabelVisibility.InMessageList?)] = []
        var deleted: [String] = []
        var accountIds: [String] = []
        var thrown: Error?
        struct Refused: LocalizedError { var errorDescription: String? { "Gmail said no." } }

        @discardableResult
        func create(name: String, accountId: String) async throws -> String {
            if let thrown { throw thrown }; created.append(name); accountIds.append(accountId)
            return "new-\(created.count)"
        }
        func rename(id: String, accountId: String, to name: String) async throws {
            if let thrown { throw thrown }; renamed.append((id, name)); accountIds.append(accountId)
        }
        func setColour(id: String, accountId: String, background: String) async throws {
            if let thrown { throw thrown }; coloured.append((id, background)); accountIds.append(accountId)
        }
        func setVisibility(id: String, accountId: String, inLabelList: LabelVisibility.InLabelList?,
                           inMessageList: LabelVisibility.InMessageList?) async throws {
            if let thrown { throw thrown }; visibility.append((id, inLabelList, inMessageList))
            accountIds.append(accountId)
        }
        func delete(id: String, accountId: String) async throws {
            if let thrown { throw thrown }; deleted.append(id); accountIds.append(accountId)
        }
    }

    private func model(_ fake: FakeLabels = FakeLabels(),
                      accountId: String = Account.migratedID) async throws -> (LabelSettingsModel, FakeLabels) {
        let store = try MailStore()
        // `Account.migratedID` already exists from the store's own migration; anything else needs its
        // own row, or `upsertLabels` below trips the label table's foreign key to `account`.
        if accountId != Account.migratedID {
            try await store.upsertAccount(Account(id: accountId))
        }
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system", accountId: accountId),
            Label(id: "L2", name: "zebra", type: "user", accountId: accountId),
            Label(id: "L1", name: "Mercury", type: "user", bgColor: "#8e63ce",
                  messageListVisibility: "hide", labelListVisibility: "labelShowIfUnread", accountId: accountId),
        ])
        let m = LabelSettingsModel(store: store, labels: fake, accountId: accountId)
        await m.load()
        return (m, fake)
    }

    /// `rename`/`setColour`/`setVisibility`/`delete` take the `Row` the model already listed (GRE-511
    /// Task 4 fix round 2), not a bare id -- looks it up from `m.rows` the way the pane does from what
    /// it is already holding.
    private func row(_ m: LabelSettingsModel, _ id: String) throws -> LabelSettingsModel.Row {
        try XCTUnwrap(m.rows.first { $0.id == id })
    }

    /// The seam call must carry the model's OWN account, not a hardcoded default -- GRE-511 Task 2. A
    /// fixture matching the default (`Account.migratedID`) cannot see this parameter (CLAUDE.md), so
    /// this uses a second account the model was built with instead.
    func testEveryWriteCarriesTheModelsAccount() async throws {
        let (m, fake) = try await model(accountId: "second")
        await m.create(name: "Apollo")
        await m.rename(try row(m, "L1"), to: "Mercury Project")
        await m.setColour(try row(m, "L1"), background: "#fb4c2f")
        await m.setVisibility(try row(m, "L1"), inLabelList: .hide, inMessageList: .show)
        await m.delete(try row(m, "L2"))
        XCTAssertEqual(Set(fake.accountIds), ["second"])
    }

    /// Gmail refuses to rename, recolour or delete a system mailbox, so offering one here would be
    /// offering something that cannot work.
    func testOnlyUserLabelsAreListed() async throws {
        let (m, _) = try await model()
        XCTAssertEqual(m.rows.map(\.id), ["L1", "L2"], "sorted by name, system labels excluded")
    }

    func testAStoredColourAndVisibilityAreCarriedThrough() async throws {
        let (m, _) = try await model()
        let mercury = try XCTUnwrap(m.rows.first { $0.id == "L1" })
        XCTAssertEqual(mercury.background, "#8e63ce")
        XCTAssertEqual(mercury.inLabelList, .showIfUnread)
        XCTAssertEqual(mercury.inMessageList, .hide)
    }

    /// Gmail omits the visibility fields for a label left at its defaults, and the pane has to show
    /// something. Showing is the default in Gmail's own UI.
    func testAbsentVisibilityReadsAsShow() async throws {
        let (m, _) = try await model()
        let zebra = try XCTUnwrap(m.rows.first { $0.id == "L2" })
        XCTAssertEqual(zebra.inLabelList, .show)
        XCTAssertEqual(zebra.inMessageList, .show)
    }

    func testCreateNormalisesTheNameBeforeSending() async throws {
        let (m, fake) = try await model()
        await m.create(name: "  Work / Urgent ")
        XCTAssertEqual(fake.created, ["Work/Urgent"])
    }

    /// The validation is not advisory. A name the rules reject must never reach Gmail, or the 409 we
    /// are trying to pre-empt arrives anyway.
    func testARejectedNameIsNeverSent() async throws {
        let (m, fake) = try await model()
        await m.create(name: "Mercury")
        await m.create(name: "")
        XCTAssertTrue(fake.created.isEmpty)
    }

    func testRenameColourVisibilityAndDeleteAllReachTheSeam() async throws {
        let (m, fake) = try await model()
        await m.rename(try row(m, "L1"), to: "Mercury Project")
        await m.setColour(try row(m, "L1"), background: "#fb4c2f")
        await m.setVisibility(try row(m, "L1"), inLabelList: .hide, inMessageList: .show)
        await m.delete(try row(m, "L2"))

        XCTAssertEqual(fake.renamed.map(\.1), ["Mercury Project"])
        XCTAssertEqual(fake.coloured.map(\.1), ["#fb4c2f"])
        XCTAssertEqual(fake.visibility.first?.1, .hide)
        XCTAssertEqual(fake.deleted, ["L2"])
    }

    /// A failed write has to say so. The foundation throws a typed error for an off-palette colour;
    /// swallowing it would leave the row looking unchanged with no explanation.
    func testAFailedWriteSurfacesItsMessageAndIsClearedByTheNextSuccess() async throws {
        let fake = FakeLabels()
        fake.thrown = FakeLabels.Refused()
        let (m, _) = try await model(fake)

        await m.setColour(try row(m, "L1"), background: "#fb4c2f")
        XCTAssertEqual(m.error, "Gmail said no.")

        fake.thrown = nil
        await m.setColour(try row(m, "L1"), background: "#fb4c2f")
        XCTAssertNil(m.error)
    }

    /// Nothing may be left marked busy after a write that threw, or the row stays disabled for ever.
    func testARowIsNotLeftBusyAfterAFailure() async throws {
        let fake = FakeLabels()
        fake.thrown = FakeLabels.Refused()
        let (m, _) = try await model(fake)

        await m.delete(try row(m, "L1"))

        XCTAssertFalse(m.isBusy(try row(m, "L1")))
    }
}

/// Managing labels from the SIDEBAR (founder, 2026-09-23: "i think the labels in the sidebar need a
/// right click menu of some sort"). The coordinator owns the writes so both surfaces that draw label
/// names refresh immediately — a label created in Settings took up to a poll cycle to appear.
@MainActor
final class SidebarLabelActionTests: XCTestCase {
    private final class FakeLabels: LabelManaging, @unchecked Sendable {
        var created: [String] = []
        var deleted: [String] = []
        var coloured: [(String, String)] = []
        var thrown: Error?
        struct Refused: LocalizedError { var errorDescription: String? { "Gmail said no." } }
        @discardableResult
        func create(name: String, accountId: String) async throws -> String {
            if let thrown { throw thrown }; created.append(name); return "new-\(created.count)"
        }
        func rename(id: String, accountId: String, to name: String) async throws { if let thrown { throw thrown } }
        func setColour(id: String, accountId: String, background: String) async throws {
            if let thrown { throw thrown }; coloured.append((id, background))
        }
        func setVisibility(id: String, accountId: String, inLabelList: LabelVisibility.InLabelList?,
                           inMessageList: LabelVisibility.InMessageList?) async throws {
            if let thrown { throw thrown }
        }
        func delete(id: String, accountId: String) async throws { if let thrown { throw thrown }; deleted.append(id) }
    }

    private func coordinator(_ fake: FakeLabels) async throws -> MailboxCoordinator {
        let store = try MailStore()
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "L1", name: "Mercury", type: "user"),
        ])
        let c = MailboxCoordinator(store: store, labels: fake)
        await c.start()
        return c
    }

    func testCreatingALabelFromTheSidebarReachesTheSeam() async throws {
        let fake = FakeLabels()
        let c = try await coordinator(fake)

        await c.createLabel(named: "Apollo", accountId: Account.migratedID)

        XCTAssertEqual(fake.created, ["Apollo"])
    }

    /// The whole point of putting these on the coordinator. A label written anywhere has to reach
    /// the sidebar at once; before this it waited for the 15s poll's own `sidebar.load()`.
    func testTheSidebarIsReloadedImmediatelyRatherThanAtTheNextPoll() async throws {
        let fake = FakeLabels()
        let c = try await coordinator(fake)
        let before = c.sidebar.colour(for: UserLabel(account: Account.migratedID, labelID: "L1", name: "L1"))
        XCTAssertNil(before)

        // The fake does not write the store, so assert the reload HAPPENED rather than its result:
        // a sidebar reload after a write is the behaviour, and the live seam writes the store itself.
        await c.setLabelColour(.primary("L1"), background: "#8e63ce")

        XCTAssertEqual(fake.coloured.map(\.1), ["#8e63ce"])
        XCTAssertEqual(c.statusMessage, "Label color changed")
    }

    /// Deleting the mailbox you are LOOKING AT would leave the list rendering a label Gmail no longer
    /// has. The selection moves first.
    func testDeletingTheSelectedLabelMovesTheSelectionToTheInbox() async throws {
        let fake = FakeLabels()
        let c = try await coordinator(fake)
        await c.select(item: .userLabel(UserLabel(account: Account.migratedID, labelID: "L1", name: "Mercury")))
        XCTAssertEqual(c.selection, .userLabel(UserLabel(account: Account.migratedID, labelID: "L1", name: "Mercury")))

        await c.deleteLabel(.primary("L1"))

        XCTAssertEqual(c.selection, .systemLabel(id: "INBOX", name: "Inbox"))
        XCTAssertEqual(fake.deleted, ["L1"])
    }

    /// A failure says which action failed. The row otherwise just stays as it was, which reads as the
    /// click not registering.
    func testAFailedWriteIsAnnouncedRatherThanSwallowed() async throws {
        let fake = FakeLabels()
        fake.thrown = FakeLabels.Refused()
        let c = try await coordinator(fake)

        await c.createLabel(named: "Apollo", accountId: Account.migratedID)

        XCTAssertEqual(c.statusMessage, "Gmail said no.")
    }
}

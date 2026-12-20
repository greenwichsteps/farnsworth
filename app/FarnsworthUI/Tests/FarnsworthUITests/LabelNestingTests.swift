import XCTest
@testable import FarnsworthUI
import MailStore

/// Gmail's "Nest label under" (founder, 2026-11-24: "how would anyone know how to create nested labels
/// unless we also build the dialog option like gmail does?"). The label dialogs take a name and an
/// optional parent; Gmail stores the pair as one name with a "/".
final class LabelNestingTests: XCTestCase {
    private func label(_ name: String, _ account: String = "a") -> UserLabel {
        UserLabel(account: account, labelID: "L_\(account)_\(name)", name: name)
    }
    private lazy var labels = [label("Travel"), label("Travel/Lisbon"), label("Travel/Lisbon/Food"),
                               label("Work"), label("Archive/2019"), label("Travel", "b")]
    private lazy var tree = LabelTree.build(labels)

    func testANameUnderAParentIsJoinedWithASlash() {
        XCTAssertEqual(LabelNesting.name("Lisbon", under: label("Travel")), "Travel/Lisbon")
        XCTAssertEqual(LabelNesting.name("Food", under: label("Travel/Lisbon")), "Travel/Lisbon/Food")
        XCTAssertEqual(LabelNesting.name("Work", under: nil), "Work")
    }

    /// The rename dialog opens on the label's own part and its current parent, as Gmail's Edit does.
    func testARenameStartsFromTheLabelsOwnPartAndItsParent() {
        let parts = LabelNesting.parts(of: labels[2], in: tree)
        XCTAssertEqual(parts.parent, labels[1])
        XCTAssertEqual(parts.name, "Food")
    }

    func testATopLevelLabelHasNoParent() {
        let parts = LabelNesting.parts(of: labels[3], in: tree)
        XCTAssertNil(parts.parent)
        XCTAssertEqual(parts.name, "Work")
    }

    /// A label whose parent label does not exist has no parent to show, so its full name stays in the
    /// name field and saving it unchanged changes nothing.
    func testAParentlessNestedNameKeepsItsFullName() {
        let parts = LabelNesting.parts(of: labels[4], in: tree)
        XCTAssertNil(parts.parent)
        XCTAssertEqual(parts.name, "Archive/2019")
    }

    /// A parent comes from the same account, in sidebar order.
    func testParentChoicesAreTheAccountsLabelsInSidebarOrder() {
        XCTAssertEqual(LabelNesting.parentChoices(account: "a", in: tree).map(\.name),
                       ["Archive/2019", "Travel", "Travel/Lisbon", "Travel/Lisbon/Food", "Work"])
        XCTAssertEqual(LabelNesting.parentChoices(account: "b", in: tree).map(\.name), ["Travel"])
    }

    /// A label cannot go under itself or anything under it.
    func testALabelCannotBeNestedUnderItselfOrItsOwnChildren() {
        XCTAssertEqual(LabelNesting.parentChoices(account: "a", in: tree, excluding: labels[0]).map(\.name),
                       ["Archive/2019", "Work"])
    }
}

/// "Add Sublabel…" on a label's menu, as in Gmail: New Label opens already nested under that label,
/// in that label's account.
@MainActor
final class AddSublabelTests: XCTestCase {
    func testAddSublabelOpensNewLabelUnderThatLabelInItsAccount() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "b", email: "b@example.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: Account.migratedID),
                                  Label(id: "L1", name: "Travel", type: "user", accountId: "b")])
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        let travel = try XCTUnwrap(c.sidebar.userLabels.first)
        c.beginCreatingLabel(applyingToSelection: false, under: travel)
        XCTAssertTrue(c.isCreatingLabel)
        XCTAssertEqual(c.newLabelParent, travel)
        XCTAssertEqual(c.newLabelDefaultAccount, "b")

        c.isCreatingLabel = false
        c.beginCreatingLabel(applyingToSelection: false)
        XCTAssertNil(c.newLabelParent, "plain New Label… starts with no parent")
    }
}

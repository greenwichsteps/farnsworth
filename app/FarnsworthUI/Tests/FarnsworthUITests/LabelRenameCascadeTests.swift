import XCTest
@testable import FarnsworthUI
import MailStore

/// Renaming a parent label renames the labels nested under it, as Gmail's own Rename does. Gmail's API
/// renames only the one label, so without this a rename of "Travel" would leave "Travel/Lisbon"
/// behind as a parentless label at the top of the sidebar.
@MainActor
final class LabelRenameCascadeTests: XCTestCase {
    final class Renames: LabelManaging, @unchecked Sendable {
        var calls: [(account: String, id: String, name: String)] = []
        var failing: Set<String> = []
        struct Refused: Error {}
        func create(name: String, accountId: String) async throws -> String { "" }
        func rename(id: String, accountId: String, to name: String) async throws {
            if failing.contains(id) { throw Refused() }
            calls.append((accountId, id, name))
        }
        func setColour(id: String, accountId: String, background: String) async throws {}
        func setVisibility(id: String, accountId: String, inLabelList: LabelVisibility.InLabelList?,
                           inMessageList: LabelVisibility.InMessageList?) async throws {}
        func delete(id: String, accountId: String) async throws {}
    }

    static let b = "second"

    /// Account A: Travel, Travel/Lisbon, travel/Lisbon/Food (other case), Travelogue (a prefix that is
    /// not a parent). Account B: its own Travel and Travel/Rome, which a rename in A must not touch.
    private func coordinator(_ labels: Renames) async throws -> MailboxCoordinator {
        let s = try MailStore()
        let a = Account.migratedID
        try await s.upsertAccount(Account(id: a, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: Self.b, email: "b@example.com", sortIndex: 1))
        try await s.upsertLabels([
            Label(id: "INBOX", name: "INBOX", type: "system", accountId: a),
            Label(id: "L1", name: "Travel", type: "user", accountId: a),
            Label(id: "L2", name: "Travel/Lisbon", type: "user", accountId: a),
            Label(id: "L3", name: "travel/Lisbon/Food", type: "user", accountId: a),
            Label(id: "L4", name: "Travelogue", type: "user", accountId: a),
            Label(id: "INBOX", name: "INBOX", type: "system", accountId: Self.b),
            Label(id: "L1", name: "Travel", type: "user", accountId: Self.b),
            Label(id: "L5", name: "Travel/Rome", type: "user", accountId: Self.b),
        ])
        let c = MailboxCoordinator(store: s, search: NoSearch(), labels: labels, scopeDefaults: .transient())
        await c.start()
        return c
    }

    private func label(_ c: MailboxCoordinator, _ account: String, _ id: String) throws -> UserLabel {
        try XCTUnwrap(c.sidebar.userLabels.first { $0.account == account && $0.labelID == id })
    }

    func testRenamingAParentRenamesEverythingUnderItParentFirst() async throws {
        let labels = Renames()
        let c = try await coordinator(labels)
        await c.renameLabel(try label(c, Account.migratedID, "L1"), to: "Trips")
        XCTAssertEqual(labels.calls.map(\.id), ["L1", "L2", "L3"])
        XCTAssertEqual(labels.calls.map(\.name), ["Trips", "Trips/Lisbon", "Trips/Lisbon/Food"])
        XCTAssertEqual(Set(labels.calls.map(\.account)), [Account.migratedID], "B's Travel/Rome is B's own")
    }

    func testRenamingAChildLeavesItsParentAndSiblingsAlone() async throws {
        let labels = Renames()
        let c = try await coordinator(labels)
        await c.renameLabel(try label(c, Account.migratedID, "L2"), to: "Travel/Porto")
        XCTAssertEqual(labels.calls.map(\.id), ["L2", "L3"])
        XCTAssertEqual(labels.calls.map(\.name), ["Travel/Porto", "Travel/Porto/Food"])
    }

    func testALabelWithNothingUnderItRenamesAlone() async throws {
        let labels = Renames()
        let c = try await coordinator(labels)
        await c.renameLabel(try label(c, Account.migratedID, "L4"), to: "Journal")
        XCTAssertEqual(labels.calls.map(\.id), ["L4"])
    }

    /// The parent's rename is the one that matters: if Gmail refuses it, nothing under it moves, so the
    /// tree is never left half renamed under a parent that kept its name.
    func testARefusedParentRenameMovesNothingUnderIt() async throws {
        let labels = Renames()
        labels.failing = ["L1"]
        let c = try await coordinator(labels)
        await c.renameLabel(try label(c, Account.migratedID, "L1"), to: "Trips")
        XCTAssertTrue(labels.calls.isEmpty)
    }
}

import XCTest
@testable import FarnsworthUI
import MailStore

/// Settings > Labels nests the way the mailbox's New Label and Rename do (founder, 2026-12-01: "making
/// a user use a slash mechanism to add nested labels was unintuitive"): a parent chosen from a list, and
/// a parent's rename carries its sublabels with it.
@MainActor
final class LabelSettingsNestingTests: XCTestCase {
    private final class FakeLabels: LabelManaging, @unchecked Sendable {
        var created: [String] = []
        var renamed: [(String, String)] = []
        var renamedIn: [String] = []
        var failRenameOf: String?
        struct Refused: Error {}
        @discardableResult
        func create(name: String, accountId: String) async throws -> String { created.append(name); return "new" }
        func rename(id: String, accountId: String, to name: String) async throws {
            if id == failRenameOf { throw Refused() }
            renamed.append((id, name)); renamedIn.append(accountId)
        }
        func setColour(id: String, accountId: String, background: String) async throws {}
        func setVisibility(id: String, accountId: String, inLabelList: LabelVisibility.InLabelList?,
                           inMessageList: LabelVisibility.InMessageList?) async throws {}
        func delete(id: String, accountId: String) async throws {}
    }

    private func model(_ fake: FakeLabels) async throws -> LabelSettingsModel {
        let store = try MailStore()
        try await store.upsertLabels([
            Label(id: "L1", name: "Work", type: "user"),
            Label(id: "L2", name: "Work/Urgent", type: "user"),
            Label(id: "L4", name: "Work/Urgent/Today", type: "user"),
            Label(id: "L3", name: "Workshop", type: "user"),
        ])
        let m = LabelSettingsModel(store: store, labels: fake, accountId: Account.migratedID)
        await m.load()
        return m
    }

    private func row(_ m: LabelSettingsModel, _ id: String) throws -> LabelSettingsModel.Row {
        try XCTUnwrap(m.rows.first { $0.id == id })
    }

    func testRenamingAParentRenamesItsSublabelsParentFirst() async throws {
        let fake = FakeLabels()
        let m = try await model(fake)
        await m.rename(try row(m, "L1"), to: "Job")
        XCTAssertEqual(fake.renamed.map(\.0), ["L1", "L2", "L4"], "parent first, then every sublabel")
        XCTAssertEqual(fake.renamed.map(\.1), ["Job", "Job/Urgent", "Job/Urgent/Today"])
    }

    func testARefusedParentRenameMovesNothing() async throws {
        let fake = FakeLabels()
        fake.failRenameOf = "L1"
        let m = try await model(fake)
        await m.rename(try row(m, "L1"), to: "Job")
        XCTAssertEqual(fake.renamed.map(\.0), [], "Gmail renames one label at a time; none moved without the parent")
    }

    func testTheParentChoicesAreThisAccountsLabelsButNeverItselfOrItsSublabels() async throws {
        let m = try await model(FakeLabels())
        let work = try XCTUnwrap(m.userLabel(try row(m, "L1")))
        XCTAssertEqual(LabelNesting.parentChoices(account: Account.migratedID, in: m.tree, excluding: work).map(\.name),
                       ["Workshop"])
        XCTAssertEqual(LabelNesting.parts(of: try XCTUnwrap(m.userLabel(try row(m, "L2"))), in: m.tree).name, "Urgent")
    }

    /// Label ids are unique only within one mailbox. A row from account A, renamed after the picker moved
    /// to account B, must not carry B's same-id label's sublabels (review 2026-12-01).
    func testARowFromAnotherAccountRenamesOnlyItself() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "a", email: "a@x.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "b", email: "b@x.com", sortIndex: 1))
        try await store.upsertLabels([
            Label(id: "L1", name: "Home", type: "user", accountId: "a"),
            Label(id: "L1", name: "Work", type: "user", accountId: "b"),
            Label(id: "L2", name: "Work/Urgent", type: "user", accountId: "b"),
        ])
        let fake = FakeLabels()
        let m = LabelSettingsModel(store: store, labels: fake, accountId: "a")
        await m.load()
        let home = try row(m, "L1")
        await m.selectAccount("b")
        XCTAssertEqual(m.rows.map(\.name).sorted(), ["Work", "Work/Urgent"])
        await m.rename(home, to: "House")
        XCTAssertEqual(fake.renamed.map(\.0), ["L1"], "account B's Work/Urgent is not Home's sublabel")
        XCTAssertEqual(fake.renamedIn, ["a"])
    }
}

import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

final class LabelManagerTests: XCTestCase {
    func testCreateInsertsLabelWithServerID() async throws {
        let store = try MailStore()
        let mgr = LabelManager(api: FakeGmailAPI(), store: store, accountId: Account.migratedID)
        let created = try await mgr.create(name: "Work/Projects")   // nested via the name
        XCTAssertEqual(created.id, "Label_1")
        XCTAssertEqual(created.name, "Work/Projects")
        let all = try await store.allLabels(accounts: [Account.migratedID])
        XCTAssertTrue(all.contains { $0.id == "Label_1" && $0.name == "Work/Projects" })
    }

    func testRenameUpdatesName() async throws {
        let store = try MailStore()
        let mgr = LabelManager(api: FakeGmailAPI(), store: store, accountId: Account.migratedID)
        let created = try await mgr.create(name: "Work")
        _ = try await mgr.rename(labelID: created.id, to: "Career")
        let all = try await store.allLabels(accounts: [Account.migratedID])
        XCTAssertTrue(all.contains { $0.id == created.id && $0.name == "Career" })
        XCTAssertFalse(all.contains { $0.name == "Work" })
    }

    func testDeleteRemovesLabelAndCascadesAssociations() async throws {
        let store = try MailStore()
        let mgr = LabelManager(api: FakeGmailAPI(), store: store, accountId: Account.migratedID)
        let created = try await mgr.create(name: "Work")
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1")])
        try await store.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: created.id)])

        try await mgr.delete(labelID: created.id)
        let all = try await store.allLabels(accounts: [Account.migratedID])
        let tagged = try await store.messages(withLabel: created.id)
        XCTAssertFalse(all.contains { $0.id == created.id })   // label gone
        XCTAssertTrue(tagged.isEmpty)                          // message_label cascaded
    }

    /// A label created, renamed or deleted through account B's manager is B's, and account A's
    /// label with the same Gmail id is untouched (GRE-511).
    func testAManagerForASecondAccountWritesUnderThatAccount() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        try await store.upsertLabels([Label(id: "Label_3", name: "Travel", type: "user", accountId: Account.migratedID)])
        let api = FakeGmailAPI()
        api.nextLabelNum = 3   // FakeGmailAPI.createLabel mints "Label_\(nextLabelNum)"; this collides
                                // on purpose with A's own "Label_3" to prove the pair, not the bare id, is the key.
        let b = LabelManager(api: api, store: store, accountId: "second")

        let created = try await b.create(name: "Receipts")
        XCTAssertEqual(created.accountId, "second")
        let bLabels = try await store.allLabels(accounts: ["second"])
        XCTAssertEqual(bLabels.map(\.name), ["Receipts"])
        let aLabels = try await store.allLabels(accounts: [Account.migratedID])
        XCTAssertEqual(aLabels.map(\.name), ["Travel"], "A's same-id label must be untouched")

        try await b.delete(labelID: "Label_3")
        let bAfter = try await store.allLabels(accounts: ["second"])
        XCTAssertTrue(bAfter.isEmpty)
        let aAfter = try await store.allLabels(accounts: [Account.migratedID])
        XCTAssertEqual(aAfter.map(\.name), ["Travel"], "deleting B's label must not delete A's")
    }

    /// The pairing above exercises create and delete; rename and update (colour) go through the same
    /// `upsertLabels([label])` write, keyed by (account, id), so they need their own proof: renaming or
    /// recolouring B's `Label_3` must not touch A's same-id row (GRE-511 final review item 5).
    func testASecondAccountsManagerRenamesAndUpdatesOnlyThatAccountsLabel() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        try await store.upsertLabels([
            Label(id: "Label_3", name: "Travel", type: "user", accountId: Account.migratedID),
            Label(id: "Label_3", name: "Receipts", type: "user", accountId: "second"),
        ])
        let b = LabelManager(api: FakeGmailAPI(), store: store, accountId: "second")

        _ = try await b.rename(labelID: "Label_3", to: "Bills")
        let bAfterRename = try await store.allLabels(accounts: ["second"])
        XCTAssertEqual(bAfterRename.map(\.name), ["Bills"])
        let aAfterRename = try await store.allLabels(accounts: [Account.migratedID])
        XCTAssertEqual(aAfterRename.map(\.name), ["Travel"], "renaming B's label must not touch A's name")

        _ = try await b.update(labelID: "Label_3", background: "#fb4c2f")
        let bAfterUpdate = try await store.allLabels(accounts: ["second"])
        XCTAssertEqual(bAfterUpdate.first?.bgColor, "#fb4c2f")
        let aAfterUpdate = try await store.allLabels(accounts: [Account.migratedID])
        XCTAssertNil(aAfterUpdate.first?.bgColor, "recolouring B's label must not touch A's colour")
    }
}

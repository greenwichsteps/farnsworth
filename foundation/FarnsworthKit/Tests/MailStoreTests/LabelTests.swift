import XCTest
@testable import MailStore

final class LabelTests: XCTestCase {
    func testUpsertAndFetch() async throws {
        let store = try MailStore()
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "L1", name: "Work", type: "user"),
        ])
        let labels = try await store.allLabels(accounts: [Account.migratedID])
        XCTAssertEqual(labels.map(\.id).sorted(), ["INBOX", "L1"])
    }

    func testUpsertReplacesExisting() async throws {
        let store = try MailStore()
        try await store.upsertLabels([Label(id: "L1", name: "Work", type: "user")])
        try await store.upsertLabels([Label(id: "L1", name: "Job", type: "user")])
        let labels = try await store.allLabels(accounts: [Account.migratedID])
        XCTAssertEqual(labels.count, 1)
        XCTAssertEqual(labels.first?.name, "Job")
    }
}

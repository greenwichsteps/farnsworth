import XCTest
@testable import MailStore

final class SyncStateTests: XCTestCase {
    func testSyncStateStartsNilThenPersistsSingleton() async throws {
        let store = try MailStore()
        let none = try await store.syncState()
        XCTAssertNil(none)
        try await store.setSyncState(SyncState(historyId: "100"))
        try await store.setSyncState(SyncState(historyId: "200"))
        let state = try await store.syncState()
        XCTAssertEqual(state?.historyId, "200")
    }
}

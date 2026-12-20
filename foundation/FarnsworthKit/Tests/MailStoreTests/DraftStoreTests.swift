import XCTest
@testable import MailStore

final class DraftStoreTests: XCTestCase {
    func testUpsertFetchDeleteWithNilMessageId() async throws {
        let s = try MailStore()
        try await s.upsertDraft(Draft(id: "D1", messageId: nil, threadId: "T9"))
        let got = try await s.draft(id: "D1")
        XCTAssertEqual(got?.id, "D1")
        XCTAssertNil(got?.messageId)
        XCTAssertEqual(got?.threadId, "T9")

        try await s.deleteDraft(id: "D1")
        let afterDelete = try await s.draft(id: "D1")
        XCTAssertNil(afterDelete)
    }
}

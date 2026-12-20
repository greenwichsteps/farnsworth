import XCTest
@testable import MailStore

/// Security review L2: each message keeps whether Gmail confirmed its From domain. NULL means never
/// captured (mail synced before this was kept), the List-Unsubscribe shape.
final class SenderAuthenticatedStoreTests: XCTestCase {
    private func seeded() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T1")])
        return s
    }

    func testTheVerdictRoundTrips() async throws {
        let s = try await seeded()
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", senderAuthenticated: false),
                                    Message(id: "M2", threadId: "T1", senderAuthenticated: true),
                                    Message(id: "M3", threadId: "T1")])
        let m1 = try await s.message(id: "M1", accountId: Account.migratedID)
        let m2 = try await s.message(id: "M2", accountId: Account.migratedID)
        let m3 = try await s.message(id: "M3", accountId: Account.migratedID)
        XCTAssertEqual(m1?.senderAuthenticated, false)
        XCTAssertEqual(m2?.senderAuthenticated, true)
        XCTAssertNil(m3?.senderAuthenticated)
    }

    /// `upsertMessages` writes every column, so a writer that does not know the verdict would blank it.
    func testASaveWithoutItKeepsTheStoredOne() async throws {
        let s = try await seeded()
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", senderAuthenticated: false)])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", subject: "changed")])
        let m = try await s.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(m?.subject, "changed")
        XCTAssertEqual(m?.senderAuthenticated, false)
    }

    func testTheGuardDoesNotLendOneAccountsVerdictToAnother() async throws {
        let s = try await seeded()
        try await s.upsertAccount(Account(id: "second", email: "b@x", sortIndex: 1))
        try await s.upsertThreads([Thread(id: "T1", accountId: "second")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", senderAuthenticated: true)])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", accountId: "second")])
        let b = try await s.message(id: "M1", accountId: "second")
        XCTAssertNil(b?.senderAuthenticated)
    }

    /// Capture on open fills only a verdict never captured; it never overwrites one sync stored.
    func testCaptureFillsOnlyAMissingVerdict() async throws {
        let s = try await seeded()
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"),
                                    Message(id: "M2", threadId: "T1", senderAuthenticated: false)])
        try await s.captureSenderAuthenticated(messageID: "M1", accountId: Account.migratedID, confirmed: true)
        try await s.captureSenderAuthenticated(messageID: "M2", accountId: Account.migratedID, confirmed: true)
        let m1 = try await s.message(id: "M1", accountId: Account.migratedID)
        let m2 = try await s.message(id: "M2", accountId: Account.migratedID)
        XCTAssertEqual(m1?.senderAuthenticated, true)
        XCTAssertEqual(m2?.senderAuthenticated, false)
    }
}

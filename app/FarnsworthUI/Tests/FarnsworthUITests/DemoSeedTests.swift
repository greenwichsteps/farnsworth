import XCTest
@testable import DemoData
import MailStore

@MainActor
final class DemoSeedTests: XCTestCase {
    func testSeedPopulatesEveryCategoryWithMixedState() async throws {
        let s = try MailStore()
        try await DemoSeed.populate(s)

        for category in MailCategory.allCases {
            let threads = try await s.threadSummaries(inCategory: category, accounts: [Account.migratedID])
            XCTAssertFalse(threads.isEmpty, "category \(category) should not be empty")
        }
        let inbox = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertTrue(inbox.contains { $0.unreadCount > 0 }, "some threads should be unread")
        XCTAssertTrue(inbox.contains { $0.messageCount > 1 }, "some threads should be multi-message")
    }
}

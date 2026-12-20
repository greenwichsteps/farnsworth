import XCTest
@testable import MailStore

final class CategoryTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "CATEGORY_PERSONAL", name: "Primary", type: "system"),
            Label(id: "CATEGORY_SOCIAL", name: "Social", type: "system"),
            Label(id: "CATEGORY_PROMOTIONS", name: "Promotions", type: "system"),
        ])
        try await s.upsertThreads([Thread(id: "T1"), Thread(id: "T2"), Thread(id: "T3"),
                                   Thread(id: "T4"), Thread(id: "T5")])
        try await s.upsertMessages([
            Message(id: "M1", threadId: "T1"), Message(id: "M2", threadId: "T2"),
            Message(id: "M3", threadId: "T3"), Message(id: "M4", threadId: "T4"),
            Message(id: "M5", threadId: "T5"),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "M1", labelId: "INBOX"), MessageLabel(messageId: "M1", labelId: "CATEGORY_SOCIAL"),
            MessageLabel(messageId: "M2", labelId: "INBOX"), MessageLabel(messageId: "M2", labelId: "CATEGORY_PERSONAL"),
            MessageLabel(messageId: "M3", labelId: "INBOX"),   // uncategorized inbox -> Primary
            MessageLabel(messageId: "M4", labelId: "INBOX"), MessageLabel(messageId: "M4", labelId: "CATEGORY_PROMOTIONS"),
            MessageLabel(messageId: "M5", labelId: "CATEGORY_SOCIAL"),   // NOT in inbox -> excluded
        ])
        return s
    }

    func testSocialIsInboxIntersectCategoryOnly() async throws {
        let s = try await store()
        let social = try await s.threadSummaries(inCategory: .social, accounts: [Account.migratedID])
        XCTAssertEqual(Set(social.map(\.id)), ["T1"])   // T5 excluded (no INBOX)
    }

    func testPrimaryIncludesPersonalAndUncategorized() async throws {
        let s = try await store()
        let primary = try await s.threadSummaries(inCategory: .primary, accounts: [Account.migratedID])
        XCTAssertEqual(Set(primary.map(\.id)), ["T2", "T3"])   // personal + uncategorized; excludes social/promo
    }

    func testPromotions() async throws {
        let s = try await store()
        let promo = try await s.threadSummaries(inCategory: .promotions, accounts: [Account.migratedID])
        XCTAssertEqual(Set(promo.map(\.id)), ["T4"])
    }

    func testEmptyCategory() async throws {
        let s = try await store()
        let forums = try await s.threadSummaries(inCategory: .forums, accounts: [Account.migratedID])
        XCTAssertTrue(forums.isEmpty)
    }

    // MARK: - GRE-219 recategorize

    func testRecategorizeMovesThreadBetweenTabs() async throws {
        let s = try await store()   // T1 starts in Social
        let before = try await s.threadSummaries(inCategory: .social, accounts: [Account.migratedID]).map(\.id)
        XCTAssertEqual(Set(before), ["T1"])

        try await s.recategorize(threadID: "T1", to: .promotions)

        let socialAfter = try await s.threadSummaries(inCategory: .social, accounts: [Account.migratedID])
        let promoAfter = try await s.threadSummaries(inCategory: .promotions, accounts: [Account.migratedID]).map(\.id)
        XCTAssertTrue(socialAfter.isEmpty)               // left Social
        XCTAssertTrue(promoAfter.contains("T1"))         // now Promotions
        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.contains { $0.addLabelIDs.contains("CATEGORY_PROMOTIONS") && $0.removeLabelIDs.contains("CATEGORY_SOCIAL") })
    }

    func testRecategorizeToPrimary() async throws {
        let s = try await store()   // T1 starts in Social
        try await s.recategorize(threadID: "T1", to: .primary)
        // Primary = in inbox, none of the other four categories -> removing Social lands it in Primary.
        let socialAfter = try await s.threadSummaries(inCategory: .social, accounts: [Account.migratedID])
        let primaryAfter = try await s.threadSummaries(inCategory: .primary, accounts: [Account.migratedID]).map(\.id)
        XCTAssertTrue(socialAfter.isEmpty)
        XCTAssertTrue(primaryAfter.contains("T1"))
    }
}

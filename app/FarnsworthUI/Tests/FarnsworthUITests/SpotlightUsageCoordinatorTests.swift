import XCTest
@testable import FarnsworthUI
import MailStore

/// What the mailbox hands Spotlight when mail is opened (GRE-784), so Farnsworth's results rank by use.
actor RecordedSpotlightUsage: SpotlightUsageRecording {
    private(set) var opened: [MailTarget] = []
    func opened(_ target: MailTarget) async { opened.append(target) }
}

@MainActor
final class SpotlightUsageCoordinatorTests: XCTestCase {
    private func seeded() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1"), Thread(id: "t2")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "a@b.com", subject: "One", internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "m2", threadId: "t2", sender: "a@b.com", subject: "Two", internalDate: Date(timeIntervalSince1970: 1)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "INBOX")])
        return s
    }

    func testOpeningAConversationTellsSpotlightItWasUsed() async throws {
        let s = try await seeded(), usage = RecordedSpotlightUsage()
        let c = MailboxCoordinator(store: s, spotlightUsage: usage)
        await c.start()
        await c.select(.thread("t1"))
        await c.lastSpotlightUsage?.value
        await c.select(.thread("t2"))
        await c.lastSpotlightUsage?.value
        let opened = await usage.opened
        XCTAssertEqual(opened, [.thread("t1"), .thread("t2")])
    }

    /// A conversation that could not be opened (gone from the store) was not used.
    func testATargetThatDoesNotOpenIsNotRecorded() async throws {
        let s = try await seeded(), usage = RecordedSpotlightUsage()
        let c = MailboxCoordinator(store: s, spotlightUsage: usage)
        await c.start()
        await c.loadOpened(.thread("missing"))
        await c.lastSpotlightUsage?.value
        let opened = await usage.opened
        XCTAssertEqual(opened, [])
    }
}

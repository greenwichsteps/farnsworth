import XCTest
@testable import FarnsworthUI
import MailStore

/// When opening a message marks it read (founder, 2026-09-29): Immediately, After 1 second (founder,
/// 2026-11-28), After 2 seconds, Manually.
@MainActor
final class MarkReadSettingTests: XCTestCase {
    /// Two unread Inbox conversations, t2 newest.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "UNREAD"].map { Label(id: $0, name: $0, type: "system") })
        for i in 1...2 {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@b.com", subject: "S\(i)",
                                                internalDate: Date(timeIntervalSince1970: Double(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "INBOX"),
                                             MessageLabel(messageId: "m\(i)", labelId: "UNREAD")])
            try await s.setBody(MessageBody(messageId: "m\(i)", html: nil, plain: "b"), messageID: "m\(i)")
        }
        return s
    }

    private func coordinator(_ s: MailStore, _ setting: MarkReadSetting,
                             delay: Duration? = .milliseconds(40)) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, markReadDelay: delay)
        c.markReadSetting = setting
        await c.start()
        return c
    }

    private func unread(_ s: MailStore, _ thread: String) async throws -> Bool {
        let ids = try await s.messageIDs(inThread: thread, withLabel: "UNREAD")
        return !ids.isEmpty
    }

    func testImmediatelyIsWhatOpeningAlwaysDid() async throws {
        let s = try await store()
        let c = await coordinator(s, .immediately)
        await c.select(.thread("t1"))
        let stillUnread = try await unread(s, "t1")
        XCTAssertFalse(stillUnread)
    }

    func testManuallyLeavesAnOpenedMessageUnread() async throws {
        let s = try await store()
        let c = await coordinator(s, .manually)
        await c.select(.thread("t1"))
        try await Task.sleep(for: .milliseconds(100))
        let stillUnread = try await unread(s, "t1")
        XCTAssertTrue(stillUnread)
        XCTAssertNil(c.pendingMarkRead)
    }

    func testAfterADelayItIsReadOnlyOnceTheTimeIsUp() async throws {
        let s = try await store()
        let c = await coordinator(s, .afterTwoSeconds, delay: .seconds(1))   // far from the 50 ms check: a slow runner cannot overtake it
        await c.select(.thread("t1"))
        // Partway through, long enough for a mark that did not wait to have landed.
        try await Task.sleep(for: .milliseconds(50))
        let partway = try await unread(s, "t1")
        XCTAssertTrue(partway, "it was read before the time was up")

        await c.pendingMarkRead?.value

        let later = try await unread(s, "t1")
        XCTAssertFalse(later)
    }

    // The trial panel covers the reading pane (SubscriptionGate), so an opened conversation behind it has not been
    // seen. It stays unread until the panel closes, and the setting applies from then (founder, 2026-12-10).

    func testBehindTheTrialPanelItStaysUnreadUntilThePanelCloses() async throws {
        let s = try await store()
        let c = await coordinator(s, .immediately)
        await c.readingPaneCoverChanged(true)
        await c.select(.thread("t1"))
        try await Task.sleep(for: .milliseconds(50))
        let behind = try await unread(s, "t1")
        XCTAssertTrue(behind, "a conversation behind the panel was read before anyone saw it")

        await c.readingPaneCoverChanged(false)

        let shown = try await unread(s, "t1")
        XCTAssertFalse(shown, "closing the panel shows the conversation, which reads it as opening did")
    }

    func testClosingThePanelStartsADelayedReadFromThen() async throws {
        let s = try await store()
        let c = await coordinator(s, .afterTwoSeconds, delay: .milliseconds(40))
        await c.readingPaneCoverChanged(true)
        await c.select(.thread("t1"))
        XCTAssertNil(c.pendingMarkRead, "no timer runs while the panel covers it")
        try await Task.sleep(for: .milliseconds(120))
        let behind = try await unread(s, "t1")
        XCTAssertTrue(behind)

        await c.readingPaneCoverChanged(false)
        let timer = try XCTUnwrap(c.pendingMarkRead, "closing the panel starts the wait")
        await timer.value

        let later = try await unread(s, "t1")
        XCTAssertFalse(later)
    }

    func testAConversationOnlyPassedBehindThePanelStaysUnread() async throws {
        let s = try await store()
        let c = await coordinator(s, .immediately)
        await c.readingPaneCoverChanged(true)
        await c.select(.thread("t1"))
        await c.select(.thread("t2"))

        await c.readingPaneCoverChanged(false)

        let passed = try await unread(s, "t1")
        let shown = try await unread(s, "t2")
        XCTAssertTrue(passed, "a conversation passed behind the panel was read")
        XCTAssertFalse(shown)
    }

    func testManuallyStaysManualWhenThePanelCloses() async throws {
        let s = try await store()
        let c = await coordinator(s, .manually)
        await c.readingPaneCoverChanged(true)
        await c.select(.thread("t1"))
        await c.readingPaneCoverChanged(false)
        try await Task.sleep(for: .milliseconds(50))
        let stillUnread = try await unread(s, "t1")
        XCTAssertTrue(stillUnread)
    }

    /// Arrowing past a message on the way to another must not read it.
    func testMovingOnBeforeTheTimeIsUpLeavesItUnread() async throws {
        let s = try await store()
        let c = await coordinator(s, .afterTwoSeconds)
        await c.select(.thread("t1"))
        let first = try XCTUnwrap(c.pendingMarkRead)

        await c.select(.thread("t2"))
        await first.value
        await c.pendingMarkRead?.value

        let passed = try await unread(s, "t1")
        let stayed = try await unread(s, "t2")
        XCTAssertTrue(passed, "a message only passed through was marked read")
        XCTAssertFalse(stayed)
    }

    func testDeselectingBeforeTheTimeIsUpLeavesItUnread() async throws {
        let s = try await store()
        let c = await coordinator(s, .afterTwoSeconds)
        await c.select(.thread("t1"))
        c.selectFromList([])

        await c.pendingMarkRead?.value

        let stillUnread = try await unread(s, "t1")
        XCTAssertTrue(stillUnread)
    }

    /// The same mail stays open through a list-mode switch, so the delayed mark must follow it rather
    /// than die on the old row's target (review, 2026-09-30).
    func testSwitchingListModeDuringTheDelayStillReadsIt() async throws {
        let s = try await store()
        let c = await coordinator(s, .afterTwoSeconds, delay: .milliseconds(150))
        await c.select(.thread("t1"))

        await c.setListMode(.messages)
        XCTAssertEqual(c.selectedTarget, .message("m1"), "precondition: the mode switch mapped the row")
        await c.pendingMarkRead?.value

        let stillUnread = try await unread(s, "t1")
        XCTAssertFalse(stillUnread, "the delayed mark was dropped by the mode switch")
    }

    /// A coordinator starts from the stored choice, before any view pushes it.
    func testACoordinatorStartsFromTheStoredChoice() async throws {
        let defaults = UserDefaults.standard
        let before = defaults.string(forKey: MarkReadSetting.storageKey)
        defaults.set(MarkReadSetting.manually.rawValue, forKey: MarkReadSetting.storageKey)
        defer { defaults.set(before, forKey: MarkReadSetting.storageKey) }

        let c = MailboxCoordinator(store: try MailStore())

        XCTAssertEqual(c.markReadSetting, .manually)
    }

    func testTheStoredKeyIsPinned() {
        XCTAssertEqual(MarkReadSetting.storageKey, "markReadOnOpen", "renaming it resets every user's choice")
        XCTAssertEqual(MarkReadSetting.defaultValue, .immediately)
    }

    /// "After 2 seconds" was stored as "afterDelay" before the 1-second choice existed; reading it
    /// back as anything else would silently change every user who picked it.
    func testTheTwoSecondChoiceKeepsItsStoredValue() {
        XCTAssertEqual(MarkReadSetting.afterTwoSeconds.rawValue, "afterDelay")
        XCTAssertEqual(MarkReadSetting(rawValue: "afterDelay"), .afterTwoSeconds)
    }

    func testTheChoicesInOrderWithTheirWaits() {
        XCTAssertEqual(MarkReadSetting.allCases.map(\.title),
                       ["Immediately", "After 1 second", "After 2 seconds", "Manually"])
        XCTAssertEqual(MarkReadSetting.allCases.map(\.delay),
                       [nil, .seconds(1), .seconds(2), nil])
    }

    /// With no test override, the wait is the chosen option's own, not one shared number.
    func testTheWaitFollowsTheChoice() async throws {
        let c = await coordinator(try await store(), .afterOneSecond, delay: nil)
        XCTAssertEqual(c.markReadWait, .seconds(1))
        c.markReadSetting = .afterTwoSeconds
        XCTAssertEqual(c.markReadWait, .seconds(2))
    }

    func testOneSecondWaitsLikeTwoDoes() async throws {
        let s = try await store()
        let c = await coordinator(s, .afterOneSecond, delay: .seconds(1))   // far from the 50 ms check: a slow runner cannot overtake it
        await c.select(.thread("t1"))
        try await Task.sleep(for: .milliseconds(50))
        let partway = try await unread(s, "t1")
        XCTAssertTrue(partway, "it was read before the time was up")
        await c.pendingMarkRead?.value
        let later = try await unread(s, "t1")
        XCTAssertFalse(later)
    }
}

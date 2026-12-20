import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

/// GRE-198, live check 2026-11-04: the window asked Gmail only when it had an edit of its own to write,
/// so a draft changed in Gmail web after this window's last save never showed the question, and Save
/// Draft with nothing new closed the window over Gmail's newer version. It now also asks when the
/// window comes back to the front and when Save Draft (or ⌘S) is pressed, and Save Draft stays open.
@MainActor
final class DraftConflictCheckTests: XCTestCase {
    typealias FakeComposing = ComposeModelTests.FakeComposing

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
            toRecipients: "bob@y.com", subject: "Hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "original body"), messageID: "m1")
        return s
    }

    /// Saved once as draft-1, nothing typed since.
    private func saved(_ c: FakeComposing) async throws -> ComposeModel {
        let m = await ComposeModel(intent: .new(to: "bob@y.com"), store: try await store(), composing: c)
        m.body = NSAttributedString(string: "mine")
        let first = await m.saveDraftNow()
        XCTAssertTrue(first)
        return m
    }

    func testComingBackToTheWindowAsksGmail() async throws {
        let c = FakeComposing()
        let m = try await saved(c)
        c.editedInGmail("draft-1")
        await m.checkGmailForChanges()
        XCTAssertEqual(m.draftConflict, .init(gmailMessageID: "gmail-edit"))
        XCTAssertEqual(c.updateDraftCallCount, 0)
    }

    func testAnUnchangedDraftStaysQuiet() async throws {
        let c = FakeComposing()
        let m = try await saved(c)
        await m.checkGmailForChanges()
        XCTAssertNil(m.draftConflict)
        XCTAssertEqual(c.draftMessageIDCalls, 1, "this look only: creating the draft had nothing to compare")
    }

    func testANewMessageNeverSavedDoesNotAsk() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "bob@y.com"), store: try await store(), composing: c)
        await m.checkGmailForChanges()
        XCTAssertEqual(c.draftMessageIDCalls, 0)
    }

    func testOfflineTheLookFailsQuietly() async throws {
        let c = FakeComposing()
        let m = try await saved(c)
        c.editedInGmail("draft-1")
        c.draftMessageIDThrows = true
        await m.checkGmailForChanges()
        XCTAssertNil(m.draftConflict)
    }

    /// The live case: nothing new here, so there was nothing to write, and the window closed.
    func testSaveDraftWithNothingNewStillAsks() async throws {
        let c = FakeComposing()
        let m = try await saved(c)
        c.editedInGmail("draft-1")
        let saved = await m.saveDraftByHand()
        XCTAssertFalse(saved)
        XCTAssertNotNil(m.draftConflict)
        XCTAssertEqual(c.updateDraftCallCount, 0)
    }

    func testSaveDraftWritesAnEditOnce() async throws {
        let c = FakeComposing()
        let m = try await saved(c)
        m.body = NSAttributedString(string: "mine, more")
        let saved = await m.saveDraftByHand()
        XCTAssertTrue(saved)
        XCTAssertEqual(c.updateDraftCallCount, 1)
        XCTAssertEqual(c.draftMessageIDCalls, 1, "the update's own look, and no second one")
        XCTAssertNil(m.draftConflict)
    }

    /// Save Draft no longer closes, so with the question open it keeps asking rather than saving a
    /// second draft beside Gmail's (which is what the close prompt's Save still does).
    func testSaveDraftDuringTheQuestionMakesNoSecondDraft() async throws {
        let c = FakeComposing()
        let m = try await saved(c)
        c.editedInGmail("draft-1")
        await m.checkGmailForChanges()
        m.body = NSAttributedString(string: "mine, more")
        let saved = await m.saveDraftByHand()
        XCTAssertFalse(saved)
        XCTAssertEqual(c.saveDraftCallCount, 1, "only the first save")
        XCTAssertEqual(c.updateDraftCallCount, 0)
    }
}

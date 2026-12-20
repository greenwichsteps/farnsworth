import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

/// GRE-198 (founder, 2026-11-03, option A): a draft changed in Gmail while open here is never written
/// over. Autosave stops and the window asks: Use Gmail's Version or Keep Mine. The fake answers what
/// Gmail does: every write gives the draft a new message id, and `editedInGmail` is another client's.
@MainActor
final class DraftConflictTests: XCTestCase {
    typealias FakeComposing = ComposeModelTests.FakeComposing
    typealias FakeOutboxing = ComposeModelTests.FakeOutboxing

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
            toRecipients: "bob@y.com", subject: "Hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "original body"), messageID: "m1")
        return s
    }

    /// A new message, saved once as draft-1, then changed in Gmail.
    private func savedThenEditedInGmail(_ c: FakeComposing, outbox: FakeOutboxing = FakeOutboxing()) async throws -> ComposeModel {
        let m = await ComposeModel(intent: .new(to: "bob@y.com"), store: try await store(), composing: c, outbox: outbox)
        m.body = NSAttributedString(string: "mine")
        let first = await m.saveDraftNow()
        XCTAssertTrue(first)
        XCTAssertEqual(c.saveDraftCallCount, 1)
        c.editedInGmail("draft-1")
        return m
    }

    func testAnUnchangedDraftIsWrittenAsBefore() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "bob@y.com"), store: try await store(), composing: c)
        m.body = NSAttributedString(string: "one")
        await m.saveDraftNow()
        m.body = NSAttributedString(string: "two")
        let saved = await m.saveDraftNow()
        XCTAssertTrue(saved)
        XCTAssertEqual(c.updateDraftCallCount, 1)
        XCTAssertEqual(c.draftMessageIDCalls, 1, "looked once, before the update")
        XCTAssertNil(m.draftConflict)
        // Its own write is not a conflict either: the next look finds the id that write left.
        m.body = NSAttributedString(string: "three")
        await m.saveDraftNow()
        XCTAssertEqual(c.updateDraftCallCount, 2)
    }

    func testAChangeInGmailStopsTheSaveAndAsks() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.body = NSAttributedString(string: "mine, more")
        let saved = await m.saveDraftNow()
        XCTAssertFalse(saved, "Gmail does not hold what is on screen")
        XCTAssertEqual(m.draftConflict, .init(gmailMessageID: "gmail-edit"))
        XCTAssertEqual(c.updateDraftCallCount, 0, "Gmail's version was not written over")
        // And it stays stopped: no second look, no write.
        m.body = NSAttributedString(string: "mine, more still")
        await m.saveDraftNow()
        XCTAssertEqual(c.updateDraftCallCount, 0)
    }

    /// A reopened draft compares with the message it was opened from.
    func testAReopenedDraftChangedSinceItOpenedAsks() async throws {
        let c = FakeComposing()
        c.gmailMessageIDs["draft-1"] = "m1"
        let m = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(), composing: c)
        m.body = NSAttributedString(string: "edited")
        await m.saveDraftNow()
        XCTAssertEqual(c.updateDraftCallCount, 1, "still the copy it opened: written")
        c.editedInGmail("draft-1")
        m.body = NSAttributedString(string: "edited again")
        await m.saveDraftNow()
        XCTAssertEqual(c.updateDraftCallCount, 1)
        XCTAssertNotNil(m.draftConflict)
    }

    /// Offline: the look fails, and the write goes ahead to fail (or land) as it always did.
    func testALookThatFailsIsNotAConflict() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        c.draftMessageIDThrows = true
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        XCTAssertNil(m.draftConflict)
        XCTAssertEqual(c.updateDraftCallCount, 1)
    }

    func testKeepMineWritesOverGmailsVersionEvenWithNothingNewTyped() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        XCTAssertNotNil(m.draftConflict)
        await m.keepMine()
        XCTAssertNil(m.draftConflict)
        XCTAssertEqual(c.updateDraftCallCount, 1)
        XCTAssertEqual(c.lastUpdatedText, "mine, more")
        // Autosave resumes against the id that write left.
        m.body = NSAttributedString(string: "mine, later")
        await m.saveDraftNow()
        XCTAssertEqual(c.updateDraftCallCount, 2)
        XCTAssertNil(m.draftConflict)
    }

    /// Live check 2026-11-04: after Keep Mine, Gmail's version stayed in Farnsworth's Drafts list beside
    /// the window's until a sync removed it. Gmail deleted it when Keep Mine replaced it; the local copy
    /// (which the sync had brought in) goes too. An ordinary write drops nothing extra.
    func testKeepMineDropsTheLocalCopyOfGmailsVersion() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        await m.keepMine()
        XCTAssertEqual(c.droppedCopies.map(\.messageID), ["gmail-edit"])
        XCTAssertEqual(c.droppedCopies.map(\.draftId), ["draft-1"])
        m.body = NSAttributedString(string: "mine, later")
        await m.saveDraftNow()
        XCTAssertEqual(c.droppedCopies.count, 1, "this window's own copies are the composer's to replace")
    }

    /// The conflict found with nothing typed since the last write (Send finds it): Keep Mine still
    /// writes, since Gmail no longer holds that write.
    func testKeepMineWritesWhenTheScreenMatchesTheLastWrite() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        await m.send()
        XCTAssertNotNil(m.draftConflict)
        await m.keepMine()
        XCTAssertEqual(c.updateDraftCallCount, 1)
    }

    func testUseGmailsVersionReopensOnItAndWritesNothing() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        let writes = m.draftWrites
        await m.useGmailVersion()
        XCTAssertEqual(c.adoptedVersions.map(\.messageID), ["gmail-edit"])
        XCTAssertEqual(c.adoptedVersions.map(\.draftId), ["draft-1"])
        XCTAssertEqual(m.reopenAs, .editDraft(messageID: "gmail-edit"))
        XCTAssertGreaterThan(m.draftWrites, writes, "the list re-reads")
        // The window is rebuilt on Gmail's copy; this model's close must not save its edits anywhere.
        await m.finalizeOnClose()
        XCTAssertEqual(c.saveDraftCallCount, 1)
        XCTAssertEqual(c.updateDraftCallCount, 0)
        XCTAssertNil(c.deletedDraftID)
    }

    func testUseGmailsVersionThatCannotLoadSaysSoAndKeepsAsking() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        c.adoptThrows = true
        await m.useGmailVersion()
        XCTAssertEqual(m.draftConflictError, ComposeModel.gmailVersionFailedMessage)
        XCTAssertNil(m.reopenAs)
        XCTAssertNotNil(m.draftConflict)
    }

    func testSendFindsTheChangeAndSendsNothing() async throws {
        let c = FakeComposing()
        let ob = FakeOutboxing()
        let m = try await savedThenEditedInGmail(c, outbox: ob)
        m.body = NSAttributedString(string: "mine, more")
        await m.send()
        XCTAssertEqual(m.sendState, .failed(ComposeModel.draftConflictSendMessage))
        XCTAssertNil(ob.enqueuedExisting)
        XCTAssertEqual(c.updateDraftCallCount, 0)
        // Asked again while it stands: refused at once.
        await m.send()
        XCTAssertNil(ob.enqueuedExisting)
    }

    /// An UNEDITED reopened draft is sent as Gmail holds it, which after a change elsewhere is not what
    /// this window shows.
    func testAnUneditedReopenedDraftChangedInGmailIsNotSent() async throws {
        let c = FakeComposing()
        let ob = FakeOutboxing()
        c.gmailMessageIDs["draft-1"] = "gmail-edit"
        let m = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(), composing: c, outbox: ob)
        await m.send()
        XCTAssertEqual(m.sendState, .failed(ComposeModel.draftConflictSendMessage))
        XCTAssertNil(ob.enqueuedExisting)
    }

    func testDontSaveLeavesGmailsVersionAlone() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.beginDiscardOnClose()
        await m.discardThenFinalize()
        XCTAssertNil(c.deletedDraftID, "a draft this window made, but Gmail's version now")
        XCTAssertEqual(c.saveDraftCallCount, 1, "and the discarded edits are not kept as a copy")

        let r = FakeComposing()
        r.gmailMessageIDs["draft-1"] = "m1"
        let reopened = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(), composing: r)
        reopened.body = NSAttributedString(string: "edited")
        await reopened.saveDraftNow()
        r.editedInGmail("draft-1")
        reopened.beginDiscardOnClose()
        await reopened.discardThenFinalize()
        XCTAssertEqual(r.updateDraftCallCount, 1, "the content read at open was not written back over it")
    }

    /// Closed with the question unanswered: Gmail's version stays the draft, and what was typed here is
    /// saved beside it, so neither is lost.
    func testClosingUnansweredKeepsBoth() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        await m.finalizeOnClose()
        XCTAssertEqual(c.saveDraftCallCount, 2, "a second draft holds this window's text")
        XCTAssertEqual(c.updateDraftCallCount, 0)
        XCTAssertNil(c.deletedDraftID)
    }

    /// Nothing typed since the last write: that is an older version of Gmail's, not worth a draft.
    func testClosingUnansweredWithNothingNewMakesNoCopy() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        await m.send()
        XCTAssertNotNil(m.draftConflict)
        await m.finalizeOnClose()
        XCTAssertEqual(c.saveDraftCallCount, 1)
    }

    // MARK: Chain review, 2026-11-03

    /// Finding 1: Keep Mine whose write failed, then Send on an unedited-since reopened draft, sent
    /// Gmail's version (the one just rejected) because nothing on screen differed from the last write.
    func testSendAfterAFailedKeepMineWritesMineFirst() async throws {
        let c = FakeComposing()
        let ob = FakeOutboxing()
        c.gmailMessageIDs["draft-1"] = "m1"
        let m = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(), composing: c, outbox: ob)
        m.body = NSAttributedString(string: "mine")
        await m.saveDraftNow()
        c.editedInGmail("draft-1")
        await m.send()
        XCTAssertNotNil(m.draftConflict)
        c.updateThrows = true
        await m.keepMine()
        c.updateThrows = false
        let before = c.updateDraftCallCount
        await m.send()
        XCTAssertEqual(c.updateDraftCallCount, before + 1, "mine was written before the draft was sent")
        XCTAssertEqual(c.lastUpdatedText, "mine")
        XCTAssertEqual(ob.enqueuedExisting?.draftId, "draft-1")
    }

    /// Finding 2: Gmail web autosaves while the draft is open there, deleting each replaced message, so
    /// the id seen at the conflict is gone by the time the button is pressed. Both choices act on the
    /// version Gmail holds NOW.
    func testUseGmailsVersionTakesTheVersionGmailHoldsNow() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        c.gmailMessageIDs["draft-1"] = "gmail-edit-2"
        await m.useGmailVersion()
        XCTAssertEqual(c.adoptedVersions.map(\.messageID), ["gmail-edit-2"])
        XCTAssertEqual(m.reopenAs, .editDraft(messageID: "gmail-edit-2"))
    }

    func testKeepMineWritesOverTheVersionGmailHoldsNow() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        c.gmailMessageIDs["draft-1"] = "gmail-edit-2"
        await m.keepMine()
        XCTAssertNil(m.draftConflict, "not a second conflict over a version already seen")
        XCTAssertEqual(c.updateDraftCallCount, 1)
    }

    /// Finding 3: the close prompt's Save (and Save Draft) did nothing while the question stood. Now it
    /// keeps both, once, and says Gmail holds what is on screen.
    func testSaveWhileAskedKeepsBothOnceAndCloses() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        let saved = await m.saveDraftWaitingForMove()
        XCTAssertTrue(saved, "the window may close")
        XCTAssertEqual(c.saveDraftCallCount, 2)
        await m.finalizeOnClose()
        XCTAssertEqual(c.saveDraftCallCount, 2, "not a second copy on close")
        XCTAssertEqual(c.updateDraftCallCount, 0)
    }

    /// Finding 4: a failed Keep Mine left its rewrite flag set, so Don't Save's own write-back was
    /// followed by a write of the edits it had just thrown away.
    func testDontSaveAfterAFailedKeepMineWritesOnlyTheContentReadAtOpen() async throws {
        let c = FakeComposing()
        c.gmailMessageIDs["draft-1"] = "m1"
        let m = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(), composing: c)
        m.body = NSAttributedString(string: "mine")
        await m.saveDraftNow()
        c.editedInGmail("draft-1")
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        XCTAssertNotNil(m.draftConflict)
        c.updateThrows = true
        await m.keepMine()
        c.updateThrows = false
        let before = c.updateDraftCallCount
        m.beginDiscardOnClose()
        await m.discardThenFinalize()
        XCTAssertEqual(c.lastUpdatedText, "original body", "the last write is the content read at open")
        // One write: the write-back. A second, of the editor's form, would drop what the editor does not
        // hold (a cut signature) from the copy just restored.
        XCTAssertEqual(c.updateDraftCallCount, before + 1)
    }

    /// A send that failed on the question is not reported again once the window has gone: the draft
    /// and the copy are both in Drafts.
    func testTheConflictSendFailureIsNotReportedAfterClose() async throws {
        let c = FakeComposing()
        let m = try await savedThenEditedInGmail(c)
        m.body = NSAttributedString(string: "mine, more")
        await m.send()
        var reported: [String] = []
        m.onFailedAfterClose = { message, _ in reported.append(message) }
        await m.finalizeOnClose()
        XCTAssertEqual(reported, [])
    }
}

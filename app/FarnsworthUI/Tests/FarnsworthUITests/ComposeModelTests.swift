import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

@MainActor
final class ComposeModelTests: XCTestCase {
    // Post-GRE-297 the MailComposing seam is draft-persistence + reply-context only; sending goes
    // through the Outboxing seam (see FakeOutboxing). So this fake no longer captures any send.
    final class FakeComposing: MailComposing, @unchecked Sendable {
        var shouldThrow = false
        struct Boom: Error {}
        var savedDraft: (to: [String], subject: String, threadId: String?)?
        var updatedDraft: (id: String, subject: String)?
        var lastUpdatedText: String?
        /// The From the draft was written with (GRE-199). Double-optional: see `FakeOutboxing.lastFrom`.
        var lastDraftFrom: String??
        var deletedDraftID: String?
        var nextDraftID = "draft-1"
        // Call counts, not just captured values: a regression where finalizeOnClose re-dispatches
        // after discardChanges would write the SAME reverted content again, so the captured value
        // alone can't tell a single write from a redundant second one.
        var saveDraftCallCount = 0
        var saveGate: SendGate?                      // parks a create (a stalled network)
        var updateDraftCallCount = 0
        var updateThrows = false                     // Gmail rejecting an update (offline, 5xx)
        var lastSavedAttachments: [ComposeAttachment]?   // what the last CREATE carried (GRE-535)
        var lastDraftRecipients: (to: [String], cc: [String], bcc: [String])?   // any write's
        func saveDraft(to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?, attachments: [ComposeAttachment], threadId: String?, from: String?, inReplyTo: String?, references: [String], accountId: String) async throws -> DraftWrite {
            saveDraftCallCount += 1
            if let saveGate { await saveGate.enter() }
            lastDraftFrom = .some(from)
            lastSavedAttachments = attachments
            lastDraftRecipients = (to, cc, bcc)
            if shouldThrow { throw Boom() }; savedDraft = (to, subject, threadId)
            return DraftWrite(draftId: nextDraftID, messageId: nextMessageID(for: nextDraftID))
        }
        func updateDraft(id: String, to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?, attachments: [ComposeAttachment], threadId: String?, from: String?, inReplyTo: String?, references: [String], accountId: String) async throws -> DraftWrite {
            updateDraftCallCount += 1
            if updateThrows { throw Boom() }
            lastDraftFrom = .some(from)
            lastDraftRecipients = (to, cc, bcc)
            updatedDraft = (id, subject)
            lastUpdatedText = text
            lastUpdatedAttachments = attachments
            lastUpdatedHTML = html
            return DraftWrite(draftId: id, messageId: nextMessageID(for: id))
        }
        /// Gmail's side of each draft (GRE-198): every write gives it a new message id, as Gmail does, and
        /// `draftMessageID` answers the current one. A test changes a draft "in Gmail" with
        /// `editedInGmail`. A draft never written here answers nil, which is never a conflict.
        var gmailMessageIDs: [String: String] = [:]
        var writeCount = 0
        var draftMessageIDCalls = 0
        var draftMessageIDThrows = false              // Gmail could not be asked (offline)
        func nextMessageID(for draft: String) -> String {
            writeCount += 1
            gmailMessageIDs[draft] = "msg-\(writeCount)"
            return "msg-\(writeCount)"
        }
        func editedInGmail(_ draft: String) { gmailMessageIDs[draft] = "gmail-edit" }
        func draftMessageID(id: String, accountId: String) async throws -> String? {
            draftMessageIDCalls += 1
            if draftMessageIDThrows { throw Boom() }
            return gmailMessageIDs[id]
        }
        var adoptedVersions: [(draftId: String, messageID: String)] = []
        var adoptThrows = false
        func adoptDraftVersion(draftId: String, messageID: String, accountId: String) async throws {
            if adoptThrows { throw Boom() }
            adoptedVersions.append((draftId, messageID))
        }
        var droppedCopies: [(draftId: String, messageID: String)] = []
        func dropReplacedDraftCopy(messageID: String, draftId: String, accountId: String) async throws {
            droppedCopies.append((draftId, messageID))
        }
        var lastUpdatedHTML: String?                          // the HTML the last UPDATE carried (GRE-546)
        var lastUpdatedAttachments: [ComposeAttachment]?   // what the last UPDATE carried (GRE-545)
        func deleteDraft(id: String, accountId: String) async throws { deletedDraftID = id }

        var resolvedDraftID: String? = "draft-1"     // returned by resolveDraftID
        func resolveDraftID(messageID: String, accountId: String) async throws -> String? { resolvedDraftID }
        var nextThreadingHeaders = ThreadingHeaders.none   // a reopened draft's own In-Reply-To/References
        func threadingHeaders(messageID: String, accountId: String) async throws -> ThreadingHeaders { nextThreadingHeaders }

        var nextReplyContext = ReplyContext(to: "list@x.com", cc: "", subject: "Re: Hi", inReplyTo: "<abc@x>", references: ["<abc@x>"], threadId: "T")
        var replyContextThrows = false               // simulate an offline compose-open fetch failure
        func replyContext(parentID: String, all: Bool, selfAddresses: Set<String>, accountId: String) async throws -> ReplyContext {
            if replyContextThrows { throw Boom() }; return nextReplyContext
        }
    }

    /// Parks whatever enqueue it is attached to until `release()`, so a test can act on the model
    /// while `sendState == .sending`. An actor, the same shape as `TestSync` in
    /// `MailboxCoordinatorTests`: an `Outboxing` method is nonisolated and runs off the MainActor,
    /// and `NSLock.lock()` is unavailable from an async context on this SDK.
    actor SendGate {
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false
        private var entered = false

        func hasEntered() -> Bool { entered }

        func enter() async {
            entered = true
            if released { return }
            await withCheckedContinuation { waiter = $0 }
        }

        func release() {
            released = true
            waiter?.resume(); waiter = nil
        }
    }

    /// Polls until `gate` has been entered, bounded (GRE-512 final review, M5), the same way
    /// `MultiAccountComposeTests.waitUntil` is: XCTest has no default per-test timeout, so an unbounded
    /// poll for a signal a regression removed spins the runner forever instead of failing. ~5 seconds.
    static func gateEntered(_ gate: SendGate) async -> Bool {
        for _ in 0..<5000 {
            if await gate.hasEntered() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    /// GRE-297: `send()` now enqueues to the durable outbox instead of dispatching synchronously
    /// via `MailComposing`, so send-path tests assert against THIS fake, not `FakeComposing`.
    final class FakeOutboxing: Outboxing, @unchecked Sendable {
        struct Enqueued { let to, cc, subject: String; let inReplyTo: String?; let threadId: String?; let attachments: [ComposeAttachment] }
        var enqueued: Enqueued?
        var enqueuedExisting: (draftId: String, threadId: String?, subject: String)?
        /// Parks BOTH enqueue paths, so a test can inspect the model mid-send.
        var gate: SendGate?
        var shouldThrow = false
        struct Boom: Error {}
        /// The hold each enqueue was handed, so a test can assert the Undo Send window reached the outbox.
        var lastSendAfter: Date??
        /// The From each enqueue was handed. Double-optional so "never called" and "called with nil"
        /// are distinguishable, which is the whole point for a header whose absence is meaningful.
        var lastFrom: String??
        var nextEntryID = "entry-1"
        func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?,
                     attachments: [ComposeAttachment], inReplyTo: String?, references: [String],
                     threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String {
            if let gate { await gate.enter() }
            if shouldThrow { throw Boom() }
            lastSendAfter = .some(sendAfter)
            lastFrom = .some(from)
            enqueued = Enqueued(to: to, cc: cc, subject: subject, inReplyTo: inReplyTo, threadId: threadId, attachments: attachments)
            return nextEntryID
        }
        func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String,
                                  sendAfter: Date?, accountId: String) async throws -> String {
            if let gate { await gate.enter() }
            if shouldThrow { throw Boom() }
            lastSendAfter = .some(sendAfter)
            enqueuedExisting = (draftId, threadId, subject)
            return nextEntryID
        }
        /// How many times the outbox was flushed, so a test can see a hold's own wake-up fire.
        var flushes = 0
        func flush() async -> [AccountSyncFailure] { flushes += 1; return [] }
        /// How many times everything was sent past its hold (the Mac going to sleep).
        var holdIgnoringFlushes = 0
        func flushIgnoringHolds() async -> [AccountSyncFailure] { holdIgnoringFlushes += 1; return [] }
        func retry(id: String) async {}
        func cancel(id: String) async {}
        var undone: String?
        var undoSucceeds = true
        func undo(id: String) async -> Bool { undone = id; return undoSucceeds }
        var undoRefused: OutboxTakeBack?
        func undoOutcome(id: String) async -> OutboxTakeBack {
            if let undoRefused { undone = id; return undoRefused }
            return await undo(id: id) ? .done : .tooLate
        }
        func entries(accounts: Set<String>) async -> [OutboxUIEntry] { [] }
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
            toRecipients: "me@self.com, Bob <bob@y.com>", cc: "carol@z.com", subject: "Hi",
            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "original body"), messageID: "m1")
        return s
    }

    func testEditDraftPrefillFetchesBodyWhenLocalEmpty() async throws {
        // A synced draft with NO cached body (GRE-375/377): prefill must fetch it, else the editor opens blank.
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "D1")])
        try await s.upsertMessages([Message(id: "dm1", threadId: "D1", toRecipients: "a@x.com", subject: "draft subj")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "dm1", labelId: "DRAFT")])
        // deliberately NO setBody
        let fake = FakeBodyFetch(store: s, content: "draft body from fetch")
        let m = await ComposeModel(intent: .editDraft(messageID: "dm1"), store: s, composing: FakeComposing(), bodyFetch: fake, outbox: FakeOutboxing())
        XCTAssertEqual(m.body.string, "draft body from fetch")
        XCTAssertEqual(fake.fetchedIDs, ["dm1"])
    }

    final class RecordingBodyFetch: BodyFetching, @unchecked Sendable {
        let store: MailStore
        let content: String
        private(set) var requested: [(messageID: String, accountId: String)] = []
        init(store: MailStore, content: String) { self.store = store; self.content = content }
        func fetchBody(messageID: String, accountId: String) async {
            requested.append((messageID, accountId))
            try? await store.setBody(MessageBody(messageId: messageID, html: nil, plain: content,
                                                 accountId: accountId), messageID: messageID)
        }
    }

    /// Task 6 fix round 1, updated by fix round 1 on GRE-205 Task 8: `Composer`'s GRE-512 single-account
    /// rule covers its own draft WRITES, not a READ of a draft row whose owner is already known. Before
    /// Task 6's fix the catch-up fetch always named `Account.migratedID`; before Task 8's fix round 1,
    /// even the INITIAL resolution of `m` did (`prefill` scanned every account only because `Intent`
    /// itself carried none). Now `Intent.editDraft` names the account directly, so editing a
    /// synced-but-uncached SECOND account's draft asks Gmail under the RIGHT account's credentials from
    /// the first read onward.
    func testEditDraftFromASecondAccountFetchesBodyWithThatAccount() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system", accountId: "second")])
        try await s.upsertThreads([Thread(id: "D-second", accountId: "second")])
        try await s.upsertMessages([Message(id: "dm-second", threadId: "D-second", toRecipients: "a@x.com",
                                            subject: "draft subj", accountId: "second")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "dm-second", labelId: "DRAFT", accountId: "second")])
        // deliberately NO setBody
        let fake = RecordingBodyFetch(store: s, content: "draft body from fetch")
        let m = await ComposeModel(intent: .editDraft(messageID: "dm-second", accountId: "second"), store: s,
                                   composing: FakeComposing(), bodyFetch: fake, outbox: FakeOutboxing())
        XCTAssertEqual(m.body.string, "draft body from fetch")
        XCTAssertEqual(fake.requested.map(\.accountId), ["second"])
    }

    func testNewSendDispatches() async throws {
        let c = FakeComposing()
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: c, outbox: ob)
        m.to = "a@b.com"; m.subject = "S"; m.body = NSAttributedString(string: "hello")
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(ob.enqueued?.to, "a@b.com"); XCTAssertEqual(ob.enqueued?.subject, "S")
    }

    /// Review 2026-12-18, compose #4: with nobody to send to, the window closed, the status bar said
    /// "Message sent." and Gmail then refused it in the Outbox.
    func testSendWithNoRecipientStaysOpenAndSaysWhatIsMissing() async throws {
        for typed in ["", "  ", "ali", "bob@"] {
            let c = FakeComposing(), ob = FakeOutboxing()
            let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: c, outbox: ob)
            m.to = typed; m.subject = "S"; m.body = NSAttributedString(string: "hello, see the attached file")
            await m.requestSend(archiving: false)
            XCTAssertEqual(m.sendState, .failed(ComposeModel.noRecipientMessage), "To: \(typed)")
            XCTAssertNil(m.attachmentPrompt, "asked about attachments before saying there is nobody to send to")
            XCTAssertNil(ob.enqueued)
        }
    }

    /// Gmail sends a message with only Cc or only Bcc.
    func testACcOnlyOrBccOnlyMessageIsSent() async throws {
        for field in [\ComposeModel.cc, \ComposeModel.bcc] {
            let ob = FakeOutboxing()
            let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: FakeComposing(), outbox: ob)
            m[keyPath: field] = "a@b.com"; m.body = NSAttributedString(string: "hello")
            await m.send()
            XCTAssertEqual(m.sendState, .queued)
            XCTAssertNotNil(ob.enqueued)
        }
    }

    func testAddingARecipientAfterwardsSends() async throws {
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: FakeComposing(), outbox: ob)
        m.body = NSAttributedString(string: "hello")
        await m.send()
        m.to = "Ann <a@b.com>"
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
    }

    func testReplyPrefillsQuoteAndDispatches() async throws {
        let c = FakeComposing()
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: c, outbox: ob)
        XCTAssertTrue(m.body.string.contains("original body"))        // quoted
        XCTAssertEqual(m.to, "list@x.com")                            // editable, from replyContext (default fake context)
        await m.send()
        XCTAssertEqual(ob.enqueued?.to, "list@x.com"); XCTAssertEqual(m.sendState, .queued)
    }

    func testReplyPrefillsEditableRecipientsFromContext() async throws {
        let fake = FakeComposing()
        fake.nextReplyContext = ReplyContext(to: "list@x.com", cc: "", subject: "Re: Hi", inReplyTo: "<abc@x>", references: ["<abc@x>"], threadId: "T")
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: fake)
        XCTAssertEqual(m.to, "list@x.com")           // editable, from the context (Reply-To honored)
        XCTAssertEqual(m.subject, "Re: Hi")
    }

    func testReplySendEnqueuesEditedRecipientThreaded() async throws {
        let fake = FakeComposing()
        fake.nextReplyContext = ReplyContext(to: "list@x.com", cc: "", subject: "Re: Hi", inReplyTo: "<abc@x>", references: ["<abc@x>"], threadId: "T")
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: fake, outbox: ob)
        m.to = "edited@y.com"                          // user edits the recipient
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(ob.enqueued?.to, "edited@y.com")   // the EDITED recipient is enqueued
        XCTAssertEqual(ob.enqueued?.inReplyTo, "<abc@x>") // with threading
        XCTAssertEqual(ob.enqueued?.threadId, "T")
    }

    func testReplyOfflineFallbackPrefixesReSubject() async throws {
        let fake = FakeComposing()
        fake.replyContextThrows = true                    // compose-open header fetch fails (offline)
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: fake)
        XCTAssertEqual(m.to, "Jane <jane@x.com>")         // fell back to the local sender
        XCTAssertEqual(m.subject, "Re: Hi")               // still Re:-prefixed offline
    }

    func testReplyAllPrefillsToAndCcFromContext() async throws {
        let c = FakeComposing()
        c.nextReplyContext = ReplyContext(to: "jane@x.com", cc: "bob@y.com, carol@z.com", subject: "Re: Hi", inReplyTo: "<m1@x>", references: ["<m1@x>"], threadId: "T")
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .replyAll(parentID: "m1"), store: try await store(), composing: c, outbox: ob)
        XCTAssertEqual(m.to, "jane@x.com")
        XCTAssertEqual(m.cc, "bob@y.com, carol@z.com")             // me@self.com excluded server-side (foundation-tested)
        await m.send()
        XCTAssertEqual(ob.enqueued?.to, "jane@x.com")
        XCTAssertEqual(ob.enqueued?.cc, "bob@y.com, carol@z.com")
    }

    func testForwardPrefillsSubjectAndBody() async throws {
        let c = FakeComposing()
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .forward(parentID: "m1"), store: try await store(), composing: c, outbox: ob)
        XCTAssertEqual(m.subject, "Hi")                               // unprefixed on the model; ComposeModel.forwardSubject prefixes it on enqueue
        XCTAssertTrue(m.body.string.contains("original body"))
        m.to = "x@y.com"
        await m.send()
        XCTAssertEqual(ob.enqueued?.to, "x@y.com"); XCTAssertEqual(ob.enqueued?.subject, "Fwd: Hi")
    }

    func testReplyQuoteUsesMessageDate() async throws {
        // The seeded parent has an internalDate, so the quote header takes the date branch, not the
        // "a previous message" fallback. (The exact date text is locale/timezone dependent, so assert
        // structurally rather than pinning the formatted string.)
        let c = FakeComposing()
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: c)
        XCTAssertTrue(m.body.string.contains("wrote:"))
        XCTAssertFalse(m.body.string.contains("a previous message"))   // date branch taken
    }

    /// Founder report, 2026-09-30: a reply's quote showed no ">" at all. Mail bodies end lines with
    /// CRLF, and Swift reads "\r\n" as ONE Character, not equal to "\n", so splitting on "\n" found
    /// no lines and only the first got a ">". Every line must be marked, and come out as "\n".
    func testQuoteMarksEveryLineOfACRLFBody() {
        let s = ComposeModel.quote(sender: "Jane", date: nil, plain: "one\r\ntwo\r\n\r\nthree").string
        XCTAssertTrue(s.hasSuffix("> one\n> two\n> \n> three"), s)
        XCTAssertFalse(s.contains("\r"))
    }

    /// A lone CR (old Mac mail) is a line break too.
    func testQuoteMarksEveryLineOfACRBody() {
        let s = ComposeModel.quote(sender: "Jane", date: nil, plain: "one\rtwo").string
        XCTAssertTrue(s.hasSuffix("> one\n> two"), s)
    }

    func testQuoteFallbackWhenNoDate() {
        let s = ComposeModel.quote(sender: "Jane", date: nil, plain: "hi").string
        XCTAssertTrue(s.contains("On a previous message, Jane wrote:"))
    }

    func testSendFailureSetsFailed() async throws {
        // .new now enqueues to the outbox rather than dispatching via `composing.send`, so the
        // throwing fake must be the outbox for this to still exercise the failure path.
        let ob = FakeOutboxing(); ob.shouldThrow = true
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: FakeComposing(), outbox: ob)
        m.to = "a@b.com"; m.subject = "S"
        await m.send()
        if case .failed = m.sendState {} else { XCTFail("expected failed") }
    }

    func testAddAttachmentsAccumulates() async throws {
        let model = await ComposeModel(intent: .new(to: ""), store: try await store(), composing: FakeComposing())
        model.addAttachments([ComposeAttachment(filename: "a.txt", mimeType: "text/plain", data: Data([1]))])
        model.addAttachments([ComposeAttachment(filename: "b.txt", mimeType: "text/plain", data: Data([2]))])
        XCTAssertEqual(model.attachments.map(\.filename), ["a.txt", "b.txt"])
    }

    func testRemoveAttachmentByID() async throws {
        let model = await ComposeModel(intent: .new(to: ""), store: try await store(), composing: FakeComposing())
        let keep = ComposeAttachment(filename: "keep.txt", mimeType: "text/plain", data: Data([1]))
        let drop = ComposeAttachment(filename: "drop.txt", mimeType: "text/plain", data: Data([2]))
        model.addAttachments([keep, drop])
        model.removeAttachment(id: drop.id)
        XCTAssertEqual(model.attachments.map(\.filename), ["keep.txt"])
    }

    func testSendPassesAttachments() async throws {
        let ob = FakeOutboxing()
        let model = await ComposeModel(intent: .new(to: ""), store: try await store(), composing: FakeComposing(), outbox: ob)
        model.to = "x@y.com"
        model.addAttachments([ComposeAttachment(filename: "r.pdf", mimeType: "application/pdf", data: Data([9]))])
        await model.send()
        XCTAssertEqual(model.sendState, .queued)
        XCTAssertEqual(ob.enqueued?.attachments.map(\.filename), ["r.pdf"])
        XCTAssertEqual(ob.enqueued?.attachments.first?.data, Data([9]))
    }

    func testForwardPassesAttachments() async throws {
        let ob = FakeOutboxing()
        let model = await ComposeModel(intent: .forward(parentID: "m1"), store: try await store(), composing: FakeComposing(), outbox: ob)
        model.to = "x@y.com"
        model.addAttachments([ComposeAttachment(filename: "f.bin", mimeType: "application/octet-stream", data: Data([7]))])
        await model.send()
        XCTAssertEqual(ob.enqueued?.subject, "Fwd: \(model.subject)")
        XCTAssertEqual(ob.enqueued?.attachments.map(\.filename), ["f.bin"])
    }

    func testSaveDraftNowCreatesThenUpdates() async throws {
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .new(to: ""), store: try await store(), composing: fake)
        model.to = "x@y.com"; model.subject = "Hi"
        await model.saveDraftNow()
        XCTAssertEqual(model.draftId, "draft-1")
        XCTAssertEqual(fake.savedDraft?.subject, "Hi")

        // An EDIT between the two saves, which GRE-474 made necessary: a second save with nothing
        // changed is now skipped rather than writing the same content again. The point of this test is
        // that the second write UPDATES the draft the first created instead of creating a second one.
        model.subject = "Hi again"
        await model.saveDraftNow()
        XCTAssertEqual(fake.updatedDraft?.id, "draft-1")
        XCTAssertEqual(fake.saveDraftCallCount, 1, "and never creates twice")
    }

    /// A name half-typed in To when autosave fires (live, 2026-11-05: "ali", then a pause) is not an
    /// address, and Gmail refuses the WHOLE draft over one header it cannot read (HTTP 400). Only the
    /// complete addresses go to Gmail; the rest stays in the window. A quoted name with a comma is one
    /// address, as the send path already reads it.
    func testADraftCarriesOnlyCompleteAddresses() async throws {
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .new(to: ""), store: try await store(), composing: fake)
        model.to = "\"Doe, John\" <j@x.com>, ali"
        model.cc = "bob@, carol@example.org"
        model.bcc = "dave"
        await model.saveDraftNow()
        XCTAssertEqual(fake.lastDraftRecipients?.to, ["\"Doe, John\" <j@x.com>"])
        XCTAssertEqual(fake.lastDraftRecipients?.cc, ["carol@example.org"])
        XCTAssertEqual(fake.lastDraftRecipients?.bcc, [])
        XCTAssertNil(model.draftSaveError)
        XCTAssertEqual(model.to, "\"Doe, John\" <j@x.com>, ali", "the window keeps what was typed")

        // An update reads the fields the same way.
        model.to = "ali@example.com, ali"
        await model.saveDraftNow()
        XCTAssertEqual(fake.updateDraftCallCount, 1)
        XCTAssertEqual(fake.lastDraftRecipients?.to, ["ali@example.com"])
    }

    /// Nothing saved to Gmail yet: closing would lose the whole draft, and the notice says so.
    func testAFailedFirstSaveSaysTheWholeDraftIsAtStake() async throws {
        let fake = FakeComposing(); fake.shouldThrow = true
        let model = await ComposeModel(intent: .new(to: ""), store: try await store(), composing: fake)
        model.to = "a@b.com"; model.subject = "one"
        await model.saveDraftNow()
        XCTAssertEqual(model.draftSaveError, ComposeModel.draftSaveFailedMessage)
    }

    func testSaveDraftNowNoOpWhenEmpty() async throws {
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .new(to: ""), store: try await store(), composing: fake)
        await model.saveDraftNow()
        XCTAssertNil(model.draftId)
        XCTAssertNil(fake.savedDraft)
    }

    /// GRE-469: `finalizeOnClose` now branches on `isDirty`/`didCreateDraftThisSession`, not
    /// `isEmpty`. For a `.new` compose the prefilled snapshot is entirely blank, so clearing the
    /// subject back to "" still makes `isDirty` false and the session-created draft is still
    /// deleted: same outcome, different (and now correct-for-replies) predicate underneath.
    func testFinalizeOnCloseDeletesDraftThatIsNoLongerDirty() async throws {
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .new(to: ""), store: try await store(), composing: fake)
        model.subject = "temp"; await model.saveDraftNow()  // dirty vs the blank prefill -> creates draft-1
        model.subject = ""                                  // back to the prefilled (blank) state -> not dirty
        await model.finalizeOnClose()
        XCTAssertEqual(fake.deletedDraftID, "draft-1")
    }

    /// GRE-469: same predicate swap as above. Typing a subject on a `.new` compose is dirty against
    /// the blank prefill, so it is still saved on close.
    func testFinalizeOnCloseSavesDirtyContent() async throws {
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .new(to: ""), store: try await store(), composing: fake)
        model.subject = "keep me"
        await model.finalizeOnClose()
        XCTAssertEqual(model.draftId, "draft-1")            // saved on close
    }

    /// GRE-512 Task 5: the 280a autosave draft is no longer deleted after the send; it IS the send.
    /// Its failed delete used to leave a live copy of the sent message in Drafts.
    func testSendSendsTheAutosavedDraftItself() async throws {
        let fake = FakeComposing()
        let ob = FakeOutboxing()
        let model = await ComposeModel(intent: .new(to: ""), store: try await store(), composing: fake, outbox: ob)
        model.to = "x@y.com"; model.subject = "Hi"
        await model.saveDraftNow()                          // draft-1 exists
        await model.send()
        XCTAssertEqual(model.sendState, .queued)
        XCTAssertEqual(ob.enqueuedExisting?.draftId, "draft-1")
        XCTAssertNil(ob.enqueued, "a second draft was created and sent")
        XCTAssertNil(fake.deletedDraftID)
    }

    func testReplyPrefillSetsParentThreadId() async throws {
        let fake = FakeComposing()
        // store()'s message m1 is in thread "T"
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: fake)
        model.body = NSAttributedString(string: "reply body")
        await model.saveDraftNow()
        XCTAssertEqual(fake.savedDraft?.threadId, "T")      // reply draft carries the parent thread
    }

    func testEditDraftPrefillsFromLocalMessage() async throws {
        let s = try await store()                          // m1 already has body "original body"
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: s, composing: fake)
        XCTAssertEqual(model.subject, "Hi")
        XCTAssertEqual(model.to, "me@self.com, Bob <bob@y.com>")
        XCTAssertEqual(model.cc, "carol@z.com")
        XCTAssertEqual(model.body.string, "original body") // the ACTUAL draft body, no quote wrapper
        XCTAssertEqual(model.draftId, "draft-1")           // resolved via resolveDraftID
        XCTAssertFalse(model.isReadOnlyDraft)              // m1 has no attachments
    }

    /// GRE-453: `.editDraft` now names a message id directly, so `prefill` no longer scans the thread
    /// for a DRAFT-labeled message at all (the old `messages(inThread:)` + `messages(withLabel:
    /// "DRAFT")` + `.last`-fallback dance this test was originally written to pin is gone). What is
    /// still real here: the thread carries a SECOND message ("later"), so this proves prefill loads
    /// exactly the named message and is not confused by, or scanning, its thread's other messages --
    /// a regression guard against any future code path that resolves `.editDraft` by thread again.
    func testEditDraftLoadsTheNamedMessageNotAnyOtherInItsThread() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system"),
                                  Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "RT")])
        try await s.upsertMessages([Message(id: "dMsg", threadId: "RT", toRecipients: "boss@x.com", subject: "My reply draft"),
                                    Message(id: "later", threadId: "RT", sender: "boss@x.com", subject: "Re: something")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "dMsg", labelId: "DRAFT"),
                                         MessageLabel(messageId: "later", labelId: "INBOX")])
        try await s.setBody(MessageBody(messageId: "dMsg", html: nil, plain: "my draft body"), messageID: "dMsg")
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .editDraft(messageID: "dMsg"), store: s, composing: fake)
        XCTAssertEqual(model.subject, "My reply draft")   // the named message, NOT the thread's other one
        XCTAssertEqual(model.body.string, "my draft body")
        XCTAssertEqual(model.to, "boss@x.com")
    }

    func testEditDraftSendEnqueuesExistingDraft() async throws {
        let s = try await store()
        let fake = FakeComposing()
        let ob = FakeOutboxing()
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: s, composing: fake, outbox: ob)
        await model.send()
        XCTAssertEqual(model.sendState, .queued)
        XCTAssertEqual(ob.enqueuedExisting?.draftId, "draft-1")   // enqueued via the outbox, not sent synchronously
        XCTAssertNil(fake.deletedDraftID)                         // the outbox consumes the draft; ComposeModel must not delete it
    }

    func testEditDraftFinalizeNeverDeletes() async throws {
        let s = try await store()
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: s, composing: fake)
        await model.finalizeOnClose()
        XCTAssertNil(fake.deletedDraftID)                   // editing an existing draft never discards it
    }

    func testReplyDraftSavesRecipients() async throws {
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: fake)
        model.body = NSAttributedString(string: "hi")
        await model.saveDraftNow()
        XCTAssertEqual(fake.savedDraft?.to, ["list@x.com"]) // reply draft carries the editable `to` (parse(to)), from replyContext
    }

    // MARK: - GRE-297 durable send outbox

    func testNewSendEnqueuesToOutbox() async throws {
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: FakeComposing(), outbox: ob)
        m.to = "a@b.com"; m.subject = "S"; m.body = NSAttributedString(string: "hello")
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(ob.enqueued?.to, "a@b.com")
    }

    func testForwardSubjectPrefixedFwdOnEnqueue() async throws {
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .forward(parentID: "m1"), store: try await store(), composing: FakeComposing(), outbox: ob)
        m.to = "a@b.com"
        await m.send()
        XCTAssertEqual(ob.enqueued?.subject, "Fwd: Hi")
    }

    func testForwardSubjectAlreadyPrefixedNotDoubled() {
        XCTAssertEqual(ComposeModel.forwardSubject("Fwd: Hi"), "Fwd: Hi")
        XCTAssertEqual(ComposeModel.forwardSubject("FW: Hi"), "FW: Hi")
        XCTAssertEqual(ComposeModel.forwardSubject("Hi"), "Fwd: Hi")
    }

    func testEnqueueThrowLeavesFailed() async throws {
        let ob = FakeOutboxing(); ob.shouldThrow = true
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: FakeComposing(), outbox: ob)
        m.to = "a@b.com"
        await m.send()
        if case .failed = m.sendState {} else { XCTFail("expected .failed") }
    }

    func testEditDraftMissingDraftIdFailsWithoutEnqueue() async throws {
        // A draft whose resolveDraftID comes back nil (e.g. deleted server-side out from under us)
        // must fail loudly rather than silently enqueueing an empty draftId.
        let s = try await store()
        let fake = FakeComposing(); fake.resolvedDraftID = nil
        let ob = FakeOutboxing()
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: s, composing: fake, outbox: ob)
        await model.send()
        if case .failed(let message) = model.sendState { XCTAssertEqual(message, ComposeModel.draftNotFoundMessage) } else { XCTFail("expected .failed") }
        XCTAssertNil(ob.enqueuedExisting)
    }

    // MARK: - GRE-518 item 2: the close prompt's Save must not close over a save that did not land

    /// The prompt closes the window only when this says true, so a false here is what keeps the text on
    /// screen. It used to close unconditionally after a save that had silently refused.
    func testTheCloseSaveReportsFailureForADraftGmailCannotFind() async throws {
        let s = try await store()
        let fake = FakeComposing(); fake.resolvedDraftID = nil
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: s, composing: fake)
        model.subject = "edited after reopening"

        let saved = await model.saveDraftWaitingForMove()

        XCTAssertFalse(saved)
        XCTAssertEqual(model.draftSaveError, ComposeModel.draftNotFoundMessage)
    }

    /// The other silent path: the write itself failing (offline, 5xx) was swallowed by a bare `catch`.
    func testTheCloseSaveReportsFailureWhenGmailRejectsTheWrite() async throws {
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: fake)
        model.to = "a@b.com"; model.subject = "one"
        let first = await model.saveDraftWaitingForMove()
        XCTAssertTrue(first, "the create landed")
        fake.updateThrows = true
        model.subject = "two"

        let saved = await model.saveDraftWaitingForMove()

        XCTAssertFalse(saved)
        // An earlier save landed, so only the latest changes are at stake.
        XCTAssertEqual(model.draftSaveError, ComposeModel.draftChangesSaveFailedMessage)
        // And it clears once a save lands, so the banner never outlives the problem.
        fake.updateThrows = false
        let retried = await model.saveDraftWaitingForMove()
        XCTAssertTrue(retried)
        XCTAssertNil(model.draftSaveError)
    }

    /// Nothing to write is not a failure: Gmail already holds what is on screen.
    func testTheCloseSaveWithNothingToWriteCountsAsSaved() async throws {
        let model = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: FakeComposing())
        let saved = await model.saveDraftWaitingForMove()
        XCTAssertTrue(saved)
    }

    /// GRE-297 live-verify finding (2026-08-26): closing the compose window after a send must NOT
    /// persist a draft. `send()` hands the message to the outbox and clears `draftId`; if
    /// `finalizeOnClose` (fired by ComposeWindow.onDisappear) then re-saves, every send leaves an
    /// orphan draft in Drafts. Observed live: one send left a duplicate DRAFT-labeled copy.
    // MARK: - GRE-292 forward re-attaches the original's attachments

    final class FakeAttachmentFetch: AttachmentFetching, @unchecked Sendable {
        var bytesByID: [String: Data] = [:]
        private(set) var requested: [(messageID: String, accountId: String, attachmentID: String)] = []
        func fetchAttachment(messageID: String, accountId: String, attachmentID: String) async -> Data? {
            requested.append((messageID, accountId, attachmentID)); return bytesByID[attachmentID]
        }
    }

    func testForwardReattachesOriginalAttachments() async throws {
        let s = try await store()   // message m1 in thread T
        try await s.upsertAttachment(Attachment(id: "att-1", messageId: "m1", filename: "report.pdf",
                                                mimeType: "application/pdf", size: 3))
        let fetch = FakeAttachmentFetch()
        fetch.bytesByID = ["att-1": Data([1, 2, 3])]
        let m = await ComposeModel(intent: .forward(parentID: "m1"), store: s, composing: FakeComposing(), attachmentFetch: fetch)
        XCTAssertEqual(m.attachments.map(\.filename), ["report.pdf"])           // re-attached from the original
        XCTAssertEqual(m.attachments.first?.mimeType, "application/pdf")
        XCTAssertEqual(m.attachments.first?.data, Data([1, 2, 3]))              // bytes fetched via the seam
    }

    /// Task 6 fix round 1, updated by fix round 1 on GRE-205 Task 8: `Composer`'s GRE-512 single-account
    /// rule covers its own draft WRITES, not a READ of a message whose owner is already known. Before
    /// Task 6's fix the re-attach fetched attachments unconditionally with `Account.migratedID`; before
    /// Task 8's fix round 1, even resolving the parent message itself did, whenever the scanning
    /// resolver happened to reach the migrated account first. Now `Intent.forward` names the account
    /// directly, so forwarding a SECOND account's message (even with no colliding id) asks Gmail under
    /// the RIGHT account's credentials from the first read onward.
    func testForwardFromASecondAccountFetchesAttachmentsWithThatAccount() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await s.upsertThreads([Thread(id: "T-second", accountId: "second")])
        try await s.upsertMessages([Message(id: "m-second", threadId: "T-second", sender: "b@x.com",
                                            subject: "Hi", internalDate: Date(timeIntervalSince1970: 1),
                                            accountId: "second")])
        try await s.upsertAttachment(Attachment(id: "att-1", messageId: "m-second", filename: "report.pdf",
                                                mimeType: "application/pdf", size: 3, accountId: "second"))
        let fetch = FakeAttachmentFetch()
        fetch.bytesByID = ["att-1": Data([1, 2, 3])]
        let m = await ComposeModel(intent: .forward(parentID: "m-second", accountId: "second"), store: s,
                                   composing: FakeComposing(), attachmentFetch: fetch)
        XCTAssertEqual(m.attachments.map(\.filename), ["report.pdf"])
        XCTAssertEqual(fetch.requested.map(\.accountId), ["second"])
    }

    func testForwardSkipsAttachmentsWhoseBytesAreUnavailable() async throws {
        // Best-effort: an attachment the seam can't serve (e.g. inline, or a fetch failure) is skipped,
        // not attached as an empty file.
        let s = try await store()
        try await s.upsertAttachment(Attachment(id: "inline-1", messageId: "m1", filename: "logo.png", mimeType: "image/png"))
        let fetch = FakeAttachmentFetch()   // returns nil for every id
        let m = await ComposeModel(intent: .forward(parentID: "m1"), store: s, composing: FakeComposing(), attachmentFetch: fetch)
        XCTAssertTrue(m.attachments.isEmpty)
    }

    func testReplyDoesNotReattachAttachments() async throws {
        // Only forward re-attaches; a reply must not carry the parent's files.
        let s = try await store()
        try await s.upsertAttachment(Attachment(id: "att-1", messageId: "m1", filename: "report.pdf", mimeType: "application/pdf"))
        let fetch = FakeAttachmentFetch()
        fetch.bytesByID = ["att-1": Data([1, 2, 3])]
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: s, composing: FakeComposing(), attachmentFetch: fetch)
        XCTAssertTrue(m.attachments.isEmpty)
    }

    // MARK: - GRE-293 pre-send attachment size guard

    func testAttachmentSizeGuardEncodedBoundary() {
        // Gmail measures the message as sent; base64 at 76 a line inflates files ~1.37x, and the cap is
        // 35,000,000 bytes. So 25 MB of files (~34.2 MB encoded) is allowed, but 26 MB (~35.6 MB) is not.
        // `AttachmentSizeGuardTests` has the exact arithmetic.
        func over(_ raw: Int) -> Bool {
            AttachmentSizeGuard.exceedsGmailLimit(estimatedBytes: AttachmentSizeGuard.estimatedMessageBytes(
                files: raw == 0 ? [] : [(raw, "f")], bodyBytes: 0, headerBytes: 0))
        }
        XCTAssertFalse(over(0))
        XCTAssertFalse(over(25_000_000))
        XCTAssertTrue(over(26_000_000))
    }

    func testSendRejectsOversizeAttachmentsWithoutEnqueue() async throws {
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: FakeComposing(), outbox: ob)
        m.to = "a@b.com"
        m.addAttachments([ComposeAttachment(filename: "big.bin", mimeType: "application/octet-stream",
                                            data: Data(count: 26_000_000))])   // ~35.6 MB encoded, over the cap
        await m.send()
        if case .failed = m.sendState {} else { XCTFail("expected .failed for oversize attachments") }
        XCTAssertNil(ob.enqueued)   // a doomed send must never reach the outbox
    }

    /// Said as soon as the files are over, not first on Send (GRE-293), with both sizes; gone again
    /// once the file is removed. A photo inside the text counts too.
    func testTheSizeNoticeShowsWhileOverTheLimit() async throws {
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: FakeComposing())
        XCTAssertNil(m.attachmentSizeNotice)
        m.addAttachments([ComposeAttachment(filename: "big.bin", mimeType: "application/octet-stream",
                                            data: Data(count: 26_000_000))])
        let notice = try XCTUnwrap(m.attachmentSizeNotice)
        XCTAssertTrue(notice.contains("26 MB") && notice.contains("25 MB"), notice)
        await m.send()
        XCTAssertEqual(m.sendState, .failed(notice), "Send says the same words")
        m.removeAttachment(id: m.attachments[0].id)
        XCTAssertNil(m.attachmentSizeNotice)
        m.autosaveTask?.cancel()
    }

    func testFinalizeAfterSendDoesNotOrphanDraft() async throws {
        let fake = FakeComposing()
        let model = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: fake, outbox: FakeOutboxing())
        model.to = "x@y.com"; model.subject = "Hi"; model.body = NSAttributedString(string: "hello")
        await model.send()
        XCTAssertEqual(model.sendState, .queued)
        await model.finalizeOnClose()               // window closes right after the send
        XCTAssertNil(fake.savedDraft)               // no draft persisted — the outbox owns the send
        XCTAssertNil(model.draftId)
    }

    // MARK: - GRE-469: a draft exists only once the user has written something

    /// The headline defect. Opening a reply prefills to/subject/body, which schedules the autosave,
    /// which used to pass its `!isEmpty` guard and create a Gmail draft for a reply nobody wrote.
    func testAnUntouchedReplyIsNotDirtyAndSavesNothing() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: composing)
        XCTAssertFalse(model.isDirty, "a freshly prefilled reply must not count as user content")
        await model.saveDraftNow()
        XCTAssertNil(composing.savedDraft, "no draft may be created for a reply the user never typed in")
        XCTAssertNil(model.draftId)
    }

    func testTypingMakesItDirty() async throws {
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: FakeComposing())
        model.body = NSAttributedString(string: model.body.string + "one more thing")
        XCTAssertTrue(model.isDirty)
    }

    func testDeletingBackToThePrefilledTextIsNotDirty() async throws {
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: FakeComposing())
        let original = model.body
        model.body = NSAttributedString(string: original.string + "typed")
        model.body = original
        XCTAssertFalse(model.isDirty, "reverting to the prefilled text must clear dirty")
    }

    func testANewComposeIsNotDirtyUntilTyped() async throws {
        let model = await ComposeModel(intent: .new(to: ""), store: try MailStore(),
                                       composing: FakeComposing())
        XCTAssertFalse(model.isDirty)
        model.subject = "hello"
        XCTAssertTrue(model.isDirty)
    }

    /// The generalised empty-draft cleanup: a draft this session created, on a compose that is no
    /// longer dirty, is deleted. A draft that existed before the window opened never is.
    func testFinalizeDeletesASessionDraftThatIsNoLongerDirty() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: composing)
        let original = model.body
        model.body = NSAttributedString(string: original.string + "typed")
        await model.saveDraftNow()
        let created = try XCTUnwrap(model.draftId)
        model.body = original                       // user deletes it again
        await model.finalizeOnClose()
        XCTAssertEqual(composing.deletedDraftID, created)
    }

    // MARK: - GRE-469: Discard

    /// Founder decision: Discard reverts this session's edits and never deletes a draft that existed
    /// before the window opened. Because autosave is live, the edits are already on the server by the
    /// time Discard is pressed, so reverting means writing the ORIGINAL content back.
    func testDiscardRestoresAReopenedDraftsOriginalContent() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(),
                                       composing: composing)
        let original = model.body.string
        model.body = NSAttributedString(string: "completely different text")
        await model.saveDraftNow()                     // autosave writes the edit
        await model.discardChanges()
        XCTAssertEqual(composing.lastUpdatedText, original,
                       "Discard must write the pre-session content back, not just close")
        XCTAssertNil(composing.deletedDraftID, "a pre-existing draft must never be deleted by Discard")
    }

    func testDiscardDeletesADraftThisSessionCreated() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: composing)
        model.body = NSAttributedString(string: model.body.string + "typed")
        await model.saveDraftNow()
        let created = try XCTUnwrap(model.draftId)
        await model.discardChanges()
        XCTAssertEqual(composing.deletedDraftID, created)
    }

    func testDiscardOnANewComposeThatNeverSavedDoesNothing() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .new(to: ""), store: try MailStore(),
                                       composing: composing)
        model.subject = "typed but never autosaved"
        await model.discardChanges()
        XCTAssertNil(composing.deletedDraftID)
        XCTAssertNil(composing.lastUpdatedText)
    }

    /// Behaviour: nothing reaches the server after Discard, even though an autosave was already
    /// pending when the user chose it.
    ///
    /// HONEST BOUND, so this is not read as coverage it does not have: this CANNOT distinguish the two
    /// mechanisms inside `discardChanges`. The reset to the prefilled snapshot is what carries it, and
    /// `autosaveTask?.cancel()` is belt and braces. A pending autosave that DOES fire finds `isDirty`
    /// false and writes nothing, so deleting the cancel leaves this test green. Mutation-verified
    /// 2026-09-18 (cancel line removed, suite still green), and recorded here rather than papered over
    /// by re-dirtying the model after Discard, which no real flow does (the view dismisses the sheet)
    /// and which would assert the implementation instead of the behaviour.
    func testNoDraftIsWrittenAfterDiscard() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: composing)
        model.body = NSAttributedString(string: model.body.string + "typed")
        model.scheduleAutosave()                       // 2s debounce, still pending
        await model.discardChanges()
        try await Task.sleep(for: .seconds(3))
        XCTAssertNil(composing.savedDraft, "no draft may be written once the user has chosen Discard")
    }

    /// FIX 1 (whole-branch review, Important). Escape was the only close control with no `.sending`
    /// gate. On a REOPENED draft that is a data-correctness bug, not a cosmetic one: `send()` has
    /// already handed THAT draft to the outbox via `enqueueExistingDraft`, so a Discard landing during
    /// the network window would `updateDraft` the pre-session content onto it and the outbox would
    /// then `drafts.send` text the user never meant to send.
    func testDiscardDuringASendDoesNotOverwriteTheDraftTheOutboxOwns() async throws {
        let composing = FakeComposing()
        let ob = FakeOutboxing()
        let gate = SendGate()
        ob.gate = gate
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(),
                                       composing: composing, outbox: ob)
        model.body = NSAttributedString(string: "what the user actually means to send")

        let send = Task { await model.send() }
        var spins = 0
        var entered = await gate.hasEntered()
        while !entered, spins < 2_000 {                // bounded: fail the assert below, never hang
            try await Task.sleep(for: .milliseconds(1))
            spins += 1
            entered = await gate.hasEntered()
        }
        XCTAssertTrue(entered, "the send never reached the outbox, so this proves nothing")
        XCTAssertEqual(model.sendState, .sending)
        let writesBeforeDiscard = composing.updateDraftCallCount

        await model.discardChanges()

        XCTAssertEqual(composing.updateDraftCallCount, writesBeforeDiscard,
                       "Discard mid-send wrote the pre-session content over the draft being sent")
        XCTAssertNil(composing.deletedDraftID)
        await gate.release()
        await send.value
        XCTAssertEqual(model.sendState, .queued)
    }

    /// The same guard from the other terminal state. `.queued` is reachable with no concurrency at
    /// all: `onChange` dismisses the sheet, but a dialog raised a moment earlier can still fire.
    func testDiscardAfterASendIsQueuedDoesNothing() async throws {
        let composing = FakeComposing()
        let ob = FakeOutboxing()
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(),
                                       composing: composing, outbox: ob)
        model.body = NSAttributedString(string: "edited then sent")
        await model.send()
        XCTAssertEqual(model.sendState, .queued)
        let writesBeforeDiscard = composing.updateDraftCallCount

        await model.discardChanges()

        XCTAssertEqual(composing.updateDraftCallCount, writesBeforeDiscard)
        XCTAssertNil(composing.deletedDraftID)
    }

    /// FIX 2 (whole-branch review, Important). `isDirty` drove the whole GRE-469 change, and it
    /// ignored attachments: attach a file to a reply, type nothing, press Escape, and the file was
    /// dropped with no prompt and no save. The old `isEmpty` predicate had preserved it, so leaving
    /// attachments out would have REGRESSED attachment preservation.
    func testAttachingAFileToAnUntouchedReplyMakesItDirty() async throws {
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: FakeComposing())
        XCTAssertFalse(model.isDirty, "a reply nobody has typed in is not dirty (GRE-469)")

        model.addAttachments([ComposeAttachment(filename: "contract.pdf", mimeType: "application/pdf",
                                                data: Data("bytes".utf8))])

        XCTAssertTrue(model.isDirty, "a file attached to an otherwise-untouched reply is work to keep")
    }

    /// The other direction, so the comparison is not just "always dirty once attachments exist": a
    /// forward re-attaches the ORIGINAL's files during prefill (GRE-292), and those are the baseline.
    func testAForwardsReattachedFilesAreNotByThemselvesDirty() async throws {
        let s = try await store()
        try await s.upsertAttachment(Attachment(id: "att-1", messageId: "m1", filename: "orig.pdf",
                                                mimeType: "application/pdf", size: 3))
        let fetch = FakeAttachmentFetch()
        fetch.bytesByID = ["att-1": Data([1, 2, 3])]
        let model = await ComposeModel(intent: .forward(parentID: "m1"), store: s,
                                       composing: FakeComposing(),
                                       attachmentFetch: fetch)
        XCTAssertEqual(model.attachments.count, 1, "the forward must have re-attached the original")
        XCTAssertFalse(model.isDirty, "files the prefill itself attached are the baseline, not an edit")
    }

    /// FIX 6 (whole-branch review). Spec §3: reopening a draft and editing nothing must produce no
    /// write. Untested until now, which mattered because this is the exact path GRE-469 changed.
    func testReopeningADraftAndEditingNothingWritesNothing() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(),
                                       composing: composing)
        XCTAssertFalse(model.isDirty)

        await model.saveDraftNow()        // the Save Draft button, and what the 2s autosave calls
        await model.finalizeOnClose()     // closing the window

        XCTAssertEqual(composing.updateDraftCallCount, 0,
                       "a draft opened and closed untouched must not be rewritten")
        XCTAssertEqual(composing.saveDraftCallCount, 0)
        XCTAssertNil(composing.deletedDraftID)
    }

    /// Regression (fix round 1): `discardChanges()` immediately followed by `finalizeOnClose()` is
    /// the exact sequence `ComposeWindow` produces. Its Discard button calls `dismiss()` right after
    /// `discardChanges()`, which tears down the sheet and fires `.onDisappear { finalizeOnClose() }`.
    /// The view chain itself is not headlessly testable, so driving the model through this pair is
    /// the closest honest proxy: it proves `finalizeOnClose` does not resurrect what Discard just
    /// reverted, for both the reopened-draft and the session-created-draft case.
    func testDiscardThenFinalizeOnCloseDoesNotReSaveAReopenedDraft() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(),
                                       composing: composing)
        let original = model.body.string
        model.body = NSAttributedString(string: "completely different text")
        await model.saveDraftNow()
        await model.discardChanges()
        XCTAssertEqual(composing.lastUpdatedText, original)
        let updatesAfterDiscard = composing.updateDraftCallCount
        await model.finalizeOnClose()
        XCTAssertEqual(composing.updateDraftCallCount, updatesAfterDiscard,
                       "finalizeOnClose must not re-dispatch a save once Discard already reverted the draft")
        XCTAssertEqual(composing.lastUpdatedText, original,
                       "the server-side draft must still hold the reverted content, not something written after")
    }

    func testDiscardThenFinalizeOnCloseDoesNotResurrectASessionDraft() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: composing)
        model.body = NSAttributedString(string: model.body.string + "typed")
        await model.saveDraftNow()
        let created = try XCTUnwrap(model.draftId)
        await model.discardChanges()
        XCTAssertEqual(composing.deletedDraftID, created)
        let savesAfterDiscard = composing.saveDraftCallCount
        await model.finalizeOnClose()
        XCTAssertEqual(composing.saveDraftCallCount, savesAfterDiscard,
                       "finalizeOnClose must not create a new draft for content Discard already threw away")
        XCTAssertNil(model.draftId, "no draft should exist on the model after a discarded session draft closes")
    }

    // MARK: - Don't Save closes the window first (founder, 2026-09-30)

    /// Don't Save used to keep the window up for the whole revert, 1-2 s on Gmail (measured live). Now
    /// the window closes at once, so the close's own `finalizeOnClose` can run BEFORE the discard has
    /// reverted anything. It must stand aside, or it would save the very edits the user threw away.
    func testAClosingDiscardKeepsTheCloseFromSavingAReopenedDraftsEdits() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(),
                                       composing: composing)
        let original = model.body.string
        model.body = NSAttributedString(string: "completely different text")
        await model.saveDraftNow()
        model.body = NSAttributedString(string: "completely different text, and more")   // unsaved
        let updatesBefore = composing.updateDraftCallCount

        model.beginDiscardOnClose()
        await model.finalizeOnClose()        // the window's own close, landing first
        XCTAssertEqual(composing.updateDraftCallCount, updatesBefore,
                       "the close saved edits the user had just chosen not to save")

        await model.discardThenFinalize()
        XCTAssertEqual(composing.lastUpdatedText, original, "the revert must still happen")
    }

    func testAClosingDiscardKeepsTheCloseFromSavingANewSessionDraft() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: composing)
        model.body = NSAttributedString(string: model.body.string + "typed")
        await model.saveDraftNow()
        let created = try XCTUnwrap(model.draftId)
        model.body = NSAttributedString(string: model.body.string + " more")   // unsaved
        let savesBefore = composing.saveDraftCallCount
        let updatesBefore = composing.updateDraftCallCount

        model.beginDiscardOnClose()
        await model.finalizeOnClose()
        XCTAssertEqual(composing.saveDraftCallCount, savesBefore)
        XCTAssertEqual(composing.updateDraftCallCount, updatesBefore)

        await model.discardThenFinalize()
        XCTAssertEqual(composing.deletedDraftID, created)
        XCTAssertNil(model.draftId)
    }

    /// Live, 2026-10-16: after Don't Save the discarded draft stayed in the list and the reading pane
    /// until the user clicked. The refresh after a draft change was hooked to the WINDOW, which Don't
    /// Save closes before the discard runs, so nothing asked the mailbox to re-read. The close tells the
    /// host once its work is done, AFTER the delete, whatever the close did.
    func testTheCloseTellsTheMailboxAfterADiscardDeletedTheDraft() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: composing)
        model.body = NSAttributedString(string: model.body.string + "typed")
        await model.saveDraftNow()
        let created = try XCTUnwrap(model.draftId)
        var deletedWhenTold: [String?] = []
        model.onClosed = { deletedWhenTold.append(composing.deletedDraftID) }

        model.beginDiscardOnClose()
        await model.finalizeOnClose()        // the window's own close: the discard owns it, so not yet
        XCTAssertEqual(deletedWhenTold, [])

        await model.discardThenFinalize()
        XCTAssertEqual(deletedWhenTold, [created], "the mailbox was not told, or was told before the delete")
    }

    /// An ordinary close that saves the draft tells it too: the window's own observer is gone by then.
    func testTheCloseTellsTheMailboxAfterSavingTheDraft() async throws {
        let composing = FakeComposing()
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                                       composing: composing)
        model.body = NSAttributedString(string: model.body.string + "typed")
        var told = 0
        model.onClosed = { told += 1 }
        await model.finalizeOnClose()
        XCTAssertEqual(composing.saveDraftCallCount, 1)
        XCTAssertEqual(told, 1)
    }

    // MARK: - GRE-453: a thread holding two drafts

    /// Two DRAFT-labelled messages sharing one thread, with different subjects.
    private func storeWithTwoDraftsInOneThread() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "twoDraftsT")])
        try await s.upsertMessages([
            Message(id: "firstDraft", threadId: "twoDraftsT", toRecipients: "a@x.com", subject: "First draft",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "secondDraft", threadId: "twoDraftsT", toRecipients: "b@x.com", subject: "Second draft",
                    internalDate: Date(timeIntervalSince1970: 2)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "firstDraft", labelId: "DRAFT"),
                                         MessageLabel(messageId: "secondDraft", labelId: "DRAFT")])
        try await s.setBody(MessageBody(messageId: "firstDraft", html: nil, plain: "first body"), messageID: "firstDraft")
        try await s.setBody(MessageBody(messageId: "secondDraft", html: nil, plain: "second body"), messageID: "secondDraft")
        return s
    }

    func testEditDraftPrefillsFromTheNamedMessageNotWhicheverIsFound() async throws {
        let store = try await storeWithTwoDraftsInOneThread()
        let model = await ComposeModel(intent: .editDraft(messageID: "secondDraft"),
                                       store: store, composing: FakeComposing())
        XCTAssertEqual(model.subject, "Second draft",
                       "the intent names a message id, so that exact draft must be the one loaded")
    }

    func testTheOtherDraftInTheSameThreadIsAlsoReachable() async throws {
        let store = try await storeWithTwoDraftsInOneThread()
        let model = await ComposeModel(intent: .editDraft(messageID: "firstDraft"),
                                       store: store, composing: FakeComposing())
        XCTAssertEqual(model.subject, "First draft")
    }

    // MARK: - GRE-474

    /// Attaching a file scheduled nothing. Every typed field had an `.onChange` calling
    /// `scheduleAutosave`, but `attachments` did not, so attaching a file and touching nothing else
    /// left the work unsaved until some later edit. GRE-468 closed the data-loss path (Escape now
    /// prompts, because `isDirty` counts attachment ids), leaving a crash or force quit as the window.
    ///
    /// Scheduled by the MODEL rather than by another `.onChange` in the view: a view trigger is
    /// invisible to tests and was forgotten once already. It also keeps the comparison off
    /// `ComposeAttachment.Equatable`, which compares the file's `Data`.
    @MainActor
    func testAttachingAFileSchedulesTheAutosave() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(),
                                   composing: c)
        m.autosaveDelay = .milliseconds(1)
        m.attachmentAutosaveDelay = .milliseconds(1)   // GRE-535: a draft with a file uses this one
        m.subject = "Something"        // content, so the save has a reason to run

        m.addAttachments([ComposeAttachment(filename: "a.pdf", mimeType: "application/pdf",
                                            data: Data("x".utf8))])
        await m.autosaveTask?.value

        XCTAssertEqual(c.saveDraftCallCount, 1, "attaching a file must schedule the autosave")
    }

    @MainActor
    func testRemovingAnAttachmentAlsoSchedulesTheAutosave() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(),
                                   composing: c)
        m.autosaveDelay = .milliseconds(1)
        m.attachmentAutosaveDelay = .milliseconds(1)
        m.subject = "Something"
        let a = ComposeAttachment(filename: "a.pdf", mimeType: "application/pdf", data: Data("x".utf8))
        m.addAttachments([a])
        await m.autosaveTask?.value
        let afterAdd = c.saveDraftCallCount + c.updateDraftCallCount

        m.removeAttachment(id: a.id)
        await m.autosaveTask?.value

        XCTAssertGreaterThan(c.saveDraftCallCount + c.updateDraftCallCount, afterAdd,
                             "removing a file is an edit too")
    }

    // MARK: - GRE-535

    /// Gmail's drafts.update takes the whole message every time, so each autosave of a draft holding
    /// files re-uploads every byte of them. Founder, 2026-11-02 (option a): while a draft holds
    /// attachments, autosave every 30 s instead of 2 s; close and Save Draft still save at once.
    ///
    /// The delays are read through `scheduledAutosaveDelay` (what the LAST schedule armed) rather
    /// than by waiting: the long delay is what is being asserted, and a test cannot sleep it out.
    @MainActor
    func testADraftHoldingAFileAutosavesAtTheLongerDelay() async throws {
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(),
                                   composing: FakeComposing())
        XCTAssertEqual(m.autosaveDelay, .seconds(2), "production defaults")
        XCTAssertEqual(m.attachmentAutosaveDelay, .seconds(30), "production defaults")
        m.autosaveDelay = .milliseconds(1)
        m.attachmentAutosaveDelay = .seconds(3600)

        m.addAttachments([ComposeAttachment(filename: "a.pdf", mimeType: "application/pdf",
                                            data: Data("x".utf8))])
        XCTAssertEqual(m.scheduledAutosaveDelay, .seconds(3600),
                       "gaining the first file arms the long delay, not the short one")
        m.subject = "Typed"
        m.scheduleAutosave()   // what the view's `.onChange` does on a keystroke
        XCTAssertEqual(m.scheduledAutosaveDelay, .seconds(3600),
                       "a keystroke in a draft with a file schedules at the attachment delay")
        m.autosaveTask?.cancel()
    }

    /// A cadence, not a debounce (review of the 2026-11-03 merge): typing steadily in a draft that holds
    /// a file still saves, at most one delay after the first unsaved edit. Re-armed on every keystroke,
    /// it saved nothing for as long as the typing went on.
    @MainActor
    func testTypingSteadilyInADraftWithAFileStillAutosaves() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(), composing: c)
        m.autosaveDelay = .milliseconds(1)
        m.attachmentAutosaveDelay = .milliseconds(300)
        m.addAttachments([ComposeAttachment(filename: "a.pdf", mimeType: "application/pdf", data: Data("x".utf8))])
        for i in 0..<15 {   // a keystroke every 100 ms for 1.5 s, never a 300 ms pause
            m.subject = "Typed \(i)"
            m.scheduleAutosave()
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThanOrEqual(c.saveDraftCallCount + c.updateDraftCallCount, 2,
                                    "a save every 300 ms of typing, not none until the typing stops")
        m.autosaveTask?.cancel()
    }

    @MainActor
    func testADraftWithoutFilesKeepsTheShortDelayAndLosingTheLastFileReturnsToIt() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(), composing: c)
        m.autosaveDelay = .milliseconds(1)
        m.attachmentAutosaveDelay = .seconds(3600)

        m.subject = "Typed"
        m.scheduleAutosave()
        XCTAssertEqual(m.scheduledAutosaveDelay, .milliseconds(1), "no file: unchanged")
        // Awaited only when the short delay was armed: a regression arming the long one would
        // otherwise hang this test for an hour instead of failing it.
        guard m.scheduledAutosaveDelay == .milliseconds(1) else { m.autosaveTask?.cancel(); return }
        await m.autosaveTask?.value
        XCTAssertEqual(c.saveDraftCallCount, 1, "and the short-delay save really runs")

        let a = ComposeAttachment(filename: "a.pdf", mimeType: "application/pdf", data: Data("x".utf8))
        m.addAttachments([a])
        XCTAssertEqual(m.scheduledAutosaveDelay, .seconds(3600))
        m.removeAttachment(id: a.id)
        XCTAssertEqual(m.scheduledAutosaveDelay, .milliseconds(1),
                       "removing the last file schedules at the short delay again")
        m.autosaveTask?.cancel()
    }

    /// Close must not wait out the 30 s: it cancels the armed autosave and writes now, files included.
    @MainActor
    func testClosingADraftHoldingAFileStillSavesAtOnce() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(), composing: c)
        m.attachmentAutosaveDelay = .seconds(3600)
        m.subject = "Typed"
        m.addAttachments([ComposeAttachment(filename: "a.pdf", mimeType: "application/pdf",
                                            data: Data("x".utf8))])

        await m.finalizeOnClose()

        XCTAssertEqual(c.saveDraftCallCount, 1, "close saves immediately, not after the long delay")
        XCTAssertEqual(c.lastSavedAttachments?.map(\.filename), ["a.pdf"])
    }

    /// Save Draft (the button and the close prompt's Save both go through `saveDraftWaitingForMove`).
    @MainActor
    func testSaveDraftWithAFileStillSavesAtOnce() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(), composing: c)
        m.attachmentAutosaveDelay = .seconds(3600)
        m.subject = "Typed"
        m.addAttachments([ComposeAttachment(filename: "a.pdf", mimeType: "application/pdf",
                                            data: Data("x".utf8))])

        let saved = await m.saveDraftWaitingForMove()

        XCTAssertTrue(saved)
        XCTAssertEqual(c.saveDraftCallCount, 1, "an explicit save does not wait for the long delay")
        m.autosaveTask?.cancel()
    }

    /// Save wrote the draft twice: `saveDraftNow()`, then `dismiss()` fired `onDisappear`, which called
    /// `finalizeOnClose`, which called `saveDraftNow()` again with identical content.
    @MainActor
    func testSavingTwiceWithNothingChangedWritesOnce() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(),
                                   composing: c)
        m.subject = "Hello"

        await m.saveDraftNow()
        await m.finalizeOnClose()

        XCTAssertEqual(c.saveDraftCallCount, 1, "one create")
        XCTAssertEqual(c.updateDraftCallCount, 0, "and no redundant update behind it")
    }

    @MainActor
    func testAnEditAfterASaveIsWrittenAgain() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(),
                                   composing: c)
        m.subject = "Hello"
        await m.saveDraftNow()

        m.subject = "Hello, changed"
        await m.saveDraftNow()

        XCTAssertEqual(c.updateDraftCallCount, 1, "the second save updates the draft the first created")
    }

    /// THE GUARD. The obvious fix for the double write is to refresh `prefilled` after a save, and it
    /// would break Discard: after an autosave, reverting would restore the autosaved EDIT rather than
    /// the pre-session content. That is the nominal-revert defect the design's 4.1 exists to prevent,
    /// and it cost a whole-branch review to surface. `lastSaved` is a SEPARATE snapshot for exactly
    /// this reason, and Discard must keep ignoring it.
    @MainActor
    func testDiscardStillRevertsToPreSessionContentAfterASave() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "dm1", threadId: "T", subject: "Original subject")])
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "dm1", labelId: "DRAFT")])
        let c = FakeComposing()
        let m = await ComposeModel(intent: .editDraft(messageID: "dm1"), store: s,
                                   composing: c)

        m.subject = "Edited, then autosaved"
        await m.saveDraftNow()          // the edit is now on the server
        await m.discardChanges()

        XCTAssertEqual(c.updatedDraft?.subject, "Original subject",
                       "Discard reverts to PRE-SESSION content, never to the autosaved edit")
    }
}

/// The list has to hear about a saved draft, or it waits for a sync tick (founder-reported
/// 2026-09-22: the draft still took five or six seconds after the store write was added).
@MainActor
final class DraftWriteSignalTests: XCTestCase {
    func testASuccessfulSaveIsAnnouncedOnce() async throws {
        let s = try MailStore()
        let composing = ComposeModelTests.FakeComposing()
        let m = await ComposeModel(intent: .new(to: ""), store: s, composing: composing, outbox: NoOutbox())
        XCTAssertEqual(m.draftWrites, 0)

        m.subject = "first"
        await m.saveDraftNow()
        XCTAssertEqual(m.draftWrites, 1, "a created draft was not announced")

        m.subject = "second"
        await m.saveDraftNow()
        XCTAssertEqual(m.draftWrites, 2, "an updated draft was not announced, so the list went stale")
    }

    /// A save that changed nothing must not announce anything: the counter drives a list re-query,
    /// and firing it on every keystroke's no-op autosave would reload the mailbox for nothing.
    func testANoOpSaveIsNotAnnounced() async throws {
        let s = try MailStore()
        let m = await ComposeModel(intent: .new(to: ""), store: s, composing: ComposeModelTests.FakeComposing(), outbox: NoOutbox())
        m.subject = "only once"
        await m.saveDraftNow()
        let after = m.draftWrites
        await m.saveDraftNow()
        XCTAssertEqual(m.draftWrites, after)
    }

    /// A FAILED write must not announce either, or the list re-queries for a draft that is not there.
    func testAFailedSaveIsNotAnnounced() async throws {
        let s = try MailStore()
        let composing = ComposeModelTests.FakeComposing()
        composing.shouldThrow = true
        let m = await ComposeModel(intent: .new(to: ""), store: s, composing: composing, outbox: NoOutbox())
        m.subject = "doomed"
        await m.saveDraftNow()
        XCTAssertEqual(m.draftWrites, 0)
    }
}

// MARK: - Signature on send (GRE-199)

@MainActor
final class ComposeSignatureTests: XCTestCase {
    private struct FakeSendAs: SendAsListing {
        var identities: [SendAsIdentity] = []
        var throws_ = false
        struct Boom: Error {}
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            if throws_ { throw Boom() }
            return identities
        }
    }

    /// A signature as Gmail stores it, which is the whole reason this does not go through the editor:
    /// a table of font tags around a remote logo, none of which `RichTextHTML` can express.
    private static let sig = #"<div><table><tr><td><b>Lee Wang</b><br>"#
        + #"<img src="https://ci3.googleusercontent.com/mail-sig/EXAMPLE"></td></tr></table></div>"#

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
            toRecipients: "me@self.com", subject: "Hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "original body"), messageID: "m1")
        return s
    }

    private func model(_ intent: ComposeModel.Intent, signature: String?) async throws -> ComposeModel {
        let ids = signature.map { [SendAsIdentity(email: "me@self.com", signatureHTML: $0, isPrimary: true)] } ?? []
        return await ComposeModel(intent: intent, store: try await store(),
                                  composing: ComposeModelTests.FakeComposing(),
                                  sendAs: FakeSendAs(identities: ids))
    }

    func testTheSignatureIsReadAtComposeOpen() async throws {
        let m = try await model(.new(to: ""), signature: Self.sig)
        XCTAssertEqual(m.signatureHTML, Self.sig)
        XCTAssertTrue(m.hasSignature)
    }

    /// Gmail returns "" for an address whose signature is not the chosen default, which is what the
    /// founder's account did until they set one. That is "none to give", not a failure, and the
    /// control must be absent rather than offering to insert nothing.
    func testAnAccountWithNoDefaultSignatureOffersNone() async throws {
        let m = try await model(.new(to: ""), signature: "")
        XCTAssertNil(m.signatureHTML)
        XCTAssertFalse(m.hasSignature)
    }

    func testAFailedLookupLeavesComposeUsableWithNoSignature() async throws {
        let m = await ComposeModel(intent: .new(to: ""), store: try await store(),
                                   composing: ComposeModelTests.FakeComposing(),
                                   sendAs: FakeSendAs(identities: [], throws_: true))
        XCTAssertNil(m.signatureHTML)
    }

    func testTheSignatureSurvivesIntactIntoTheOutgoingHTML() async throws {
        let m = try await model(.new(to: ""), signature: Self.sig)
        m.body = NSAttributedString(string: "Hello")

        let out = m.outgoingBody()

        XCTAssertTrue(out.html.contains(Self.sig), "the signature was rewritten:\n\(out.html)")
        XCTAssertTrue(out.text.contains("Lee Wang"), "the plain alternative is unsigned: \(out.text)")
    }

    /// Founder decision, 2026-09-23. Below the quote it would read as the quoted person's signature.
    func testOnAReplyTheSignatureSitsAboveTheQuotedOriginal() async throws {
        let m = try await model(.reply(parentID: "m1"), signature: Self.sig)

        let out = m.outgoingBody()

        let sig = try XCTUnwrap(out.html.range(of: "Lee Wang"))
        let quote = try XCTUnwrap(out.html.range(of: "original body"))
        XCTAssertLessThan(sig.lowerBound, quote.lowerBound, out.html)
    }

    /// A signature that cannot be switched off for one message is a signature
    /// that gets deleted from the account.
    func testTurningTheSignatureOffLeavesTheMessageUnsigned() async throws {
        let m = try await model(.reply(parentID: "m1"), signature: Self.sig)
        m.includeSignature = false

        let out = m.outgoingBody()

        XCTAssertFalse(out.html.contains("Lee Wang"), out.html)
        XCTAssertTrue(out.html.contains("original body"), "the quote went with it")
    }

    /// The regression guard for the whole change. Splitting the editor at the quote and rejoining the
    /// halves must be an IDENTITY when there is no signature, or every reply sent by every account
    /// without one silently changes shape.
    func testWithNoSignatureTheReplyIsByteIdenticalToSerialisingTheWholeEditor() async throws {
        let m = try await model(.reply(parentID: "m1"), signature: nil)
        m.body = {
            let out = NSMutableAttributedString(string: "My answer")
            out.append(m.body)
            return out
        }()

        let out = m.outgoingBody()

        XCTAssertEqual(out.html, RichTextHTML.html(from: m.body))
        XCTAssertEqual(out.text, RichTextHTML.plainText(from: m.body))
    }
}

// MARK: - Quoting an HTML-only message (founder, 2026-09-23)

@MainActor
final class QuotableBodyTests: XCTestCase {
    /// The plain part is used as-is when it says what the HTML says (the common case, which keeps its
    /// own line breaks and nested "> " levels), Gmail's " <https://…>" after link text included.
    func testAPlainPartThatMatchesTheHTMLIsUsedUnchanged() {
        let b = MessageBody(messageId: "m",
                            html: "<div>Hello there,</div><div>see <a href=\"https://x.com/y\">the doc</a></div>",
                            plain: "Hello there,\nsee the doc <https://x.com/y>")
        XCTAssertEqual(ComposeModel.quotableBody(b), "Hello there,\nsee the doc <https://x.com/y>")
    }

    /// Security review M1 (2026-10-02, founder: quote what was DISPLAYED): a sender can make the plain
    /// part say something the HTML never showed; a reply (folded, then Reply All) would re-send it
    /// under the user's name. When the two disagree, the quote is what was shown.
    func testAPlainPartThatSaysSomethingElseIsNotQuoted() {
        let b = MessageBody(messageId: "m", html: "<div>Lunch at noon?</div>",
                            plain: "Lunch at noon?\nAlso, re-authenticate at https://evil.example now.")
        XCTAssertEqual(ComposeModel.quotableBody(b), "Lunch at noon?")
    }

    /// The HTML's text never carries its stylesheet or scripts (newsletters put CSS in <style>).
    func testStyleAndScriptNeverReachTheQuote() {
        let b = MessageBody(messageId: "m",
                            html: "<html><head><title>T</title><style>.a{color:red}</style></head><body><div>Hi</div><script>x()</script></body></html>",
                            plain: nil)
        XCTAssertEqual(ComposeModel.quotableBody(b), "Hi")
    }

    /// Quoted history inside the HTML keeps its levels as "> " lines.
    func testBlockquotesInTheHTMLBecomeQuotedLines() {
        let b = MessageBody(messageId: "m",
                            html: "<div>new</div><blockquote><div>old</div><blockquote><div>older</div></blockquote></blockquote>",
                            plain: nil)
        XCTAssertEqual(ComposeModel.quotableBody(b), "new\n> old\n> > older")
    }

    /// The defect this fixes: `BodyFetcher` stores `plain` exactly as MIME gave it, so an HTML-only
    /// message had nothing to quote and the reply went out with an attribution line above an empty
    /// quote. Four of the 90 bodies in the founder's own store are like this.
    func testAnHTMLOnlyMessageIsQuotedFromItsHTML() {
        let b = MessageBody(messageId: "m", html: "<div>Hello <b>there</b></div><div>second line</div>",
                            plain: nil)
        XCTAssertEqual(ComposeModel.quotableBody(b), "Hello there\nsecond line")
    }

    /// Gmail sometimes gives an empty string rather than omitting the part.
    func testAnEmptyPlainPartCountsAsAbsent() {
        let b = MessageBody(messageId: "m", html: "<div>from the html</div>", plain: "   \n  ")
        XCTAssertEqual(ComposeModel.quotableBody(b), "from the html")
    }

    func testNothingAtAllQuotesAsEmptyRatherThanCrashing() {
        XCTAssertEqual(ComposeModel.quotableBody(nil), "")
        XCTAssertEqual(ComposeModel.quotableBody(MessageBody(messageId: "m", html: nil, plain: nil)), "")
    }
}

// MARK: - Which signature (GRE-199)

final class SignatureChoiceTests: XCTestCase {
    func testThePrimaryAddressIsTheOneThatSigns() {
        let ids = [SendAsIdentity(email: "alias@x.com", signatureHTML: "<i>alias</i>"),
                   SendAsIdentity(email: "me@x.com", signatureHTML: "<b>me</b>", isPrimary: true)]
        XCTAssertEqual(SignatureChoice.signature(in: ids), "<b>me</b>")
    }

    /// Gmail has never been observed to return no primary, but a From picker is not built, so there
    /// must be no way to end up with nothing to sign as.
    func testWithNoPrimaryFlaggedTheFirstAddressIsUsed() {
        let ids = [SendAsIdentity(email: "a@x.com", signatureHTML: "<b>a</b>"),
                   SendAsIdentity(email: "b@x.com", signatureHTML: "<b>b</b>")]
        XCTAssertEqual(SignatureChoice.signature(in: ids), "<b>a</b>")
    }

    func testNoAddressesMeansNoSignature() {
        XCTAssertNil(SignatureChoice.signature(in: []))
        XCTAssertNil(SignatureChoice.identity(in: []))
    }

    func testAWhitespaceOnlySignatureIsNone() {
        XCTAssertNil(SignatureChoice.signature(in: [SendAsIdentity(email: "a@x.com",
                                                                   signatureHTML: "  \n ", isPrimary: true)]))
    }
}

/// Send and Archive (GRE-201), the compose half. The archive itself belongs to the sheet's host,
/// which owns a coordinator; the model's only job is to say WHICH thread and WHETHER the send
/// actually happened.
@MainActor
final class SendAndArchiveTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing
    private typealias FakeOutboxing = ComposeModelTests.FakeOutboxing
    private typealias SendGate = ComposeModelTests.SendGate

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
            toRecipients: "me@self.com", subject: "Hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "original"), messageID: "m1")
        return s
    }

    private func reply(_ c: FakeComposing, _ ob: FakeOutboxing) async throws -> ComposeModel {
        await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(),
                           composing: c, outbox: ob)
    }

    func testAReplyNamesItsThreadForArchiving() async throws {
        let m = try await reply(FakeComposing(), FakeOutboxing())
        XCTAssertTrue(m.canSendAndArchive)
        await m.sendAndArchive()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(m.archiveOnSendThreadID, "T")
        XCTAssertEqual(m.archiveOnSendAccountID, Account.migratedID,
                       "the account of the message actually being replied to, not a hardcoded default")
    }

    /// GRE-205 fix round 1. Reply is reachable from any open conversation, so the thread Send and
    /// Archive archives can belong to a SECOND account: `Composer` staying single-account (GRE-512)
    /// covers what account the OUTBOUND message is filed under, not what account it is REPLYING to.
    /// The fixture puts the same thread id "T" under BOTH accounts, the shape this defect needs to be
    /// visible in, and checks each account's own "T" separately after archiving only the reply's.
    /// Message ids are DISTINCT ("m-primary"/"m-second"); `testAReplyToACollidingMessageIDQuotesAndArchivesTheOwnersCopy`
    /// below is the genuinely colliding-id sibling.
    func testAReplyToASecondAccountsMessageArchivesThatAccountsThreadOnly() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "INBOX", name: "INBOX", type: "system", accountId: "second")])
        try await s.upsertThreads([Thread(id: "T"), Thread(id: "T", accountId: "second")])
        try await s.upsertMessages([
            Message(id: "m-primary", threadId: "T", sender: "a@x.com", toRecipients: "me@self.com",
                    subject: "Hi", internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m-second", threadId: "T", sender: "b@x.com", toRecipients: "me2@self.com",
                    subject: "Hi", internalDate: Date(timeIntervalSince1970: 2), accountId: "second"),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m-primary", labelId: "INBOX"),
                                         MessageLabel(messageId: "m-second", labelId: "INBOX", accountId: "second")])
        try await s.setBody(MessageBody(messageId: "m-second", html: nil, plain: "original", accountId: "second"),
                           messageID: "m-second")

        let composing = FakeComposing()
        // The context fetch's own threadId, deliberately also "T": it is what `archiveTarget` actually
        // reads (`replyThreadId ?? parentThreadId`), and it must agree with the parent message's thread
        // for this to be testing the real path rather than the offline fallback.
        composing.nextReplyContext = ReplyContext(to: "b@x.com", cc: "", subject: "Re: Hi",
                                                  inReplyTo: "<m-second@x>", references: [], threadId: "T")
        let outbox = FakeOutboxing()
        let m = await ComposeModel(intent: .reply(parentID: "m-second", accountId: "second"), store: s,
                                   composing: composing, outbox: outbox)
        await m.sendAndArchive()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(m.archiveOnSendThreadID, "T")
        XCTAssertEqual(m.archiveOnSendAccountID, "second", "the reply's own account, not Compose's default")

        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        await c.afterSend(MailboxCoordinator.SendOutcome(archiveThreadID: m.archiveOnSendThreadID,
                                                         archiveAccountID: m.archiveOnSendAccountID,
                                                         entryID: m.queuedEntryID, holdSeconds: 0))

        let secondLabels = try await s.labelIDs(forMessage: "m-second", accountId: "second")
        XCTAssertFalse(secondLabels.contains("INBOX"), "second's own T must be archived")
        let primaryLabels = try await s.labelIDs(forMessage: "m-primary", accountId: Account.migratedID)
        XCTAssertTrue(primaryLabels.contains("INBOX"), "primary's colliding T must be untouched")
    }

    /// The genuinely colliding sibling above: both accounts hold the SAME message id "M" in the SAME
    /// thread id "T", with different bodies, so a reply that read the WRONG account's copy would still
    /// compile, still find a message, and still send something -- just the wrong quote, into the wrong
    /// person's thread. `Intent.reply` naming the account directly (fix round 1 on GRE-205 Task 8) is
    /// what a bare id could never settle here: the deleted `resolveMessage` scan across
    /// `store.accounts()` would have returned WHICHEVER of the two accounts came first from that list,
    /// deterministically wrong for whichever one did not.
    ///
    /// Mutation-checked: temporarily changing `prefill`'s `store.message(id: id, accountId: accountId)`
    /// call in the `.reply`/`.replyAll`/`.forward` case to read `accountId: Account.migratedID` instead
    /// makes this fail (`B's body` never appears; `archiveOnSendAccountID` reads `Account.migratedID`),
    /// confirming the test can see the defect it is named for. Restored by hand afterward.
    func testAReplyToACollidingMessageIDQuotesAndArchivesTheOwnersCopy() async throws {
        let s = try MailStore()
        let a = Account.migratedID, b = "second"
        try await s.upsertAccount(Account(id: a, email: "personal@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "work@example.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: a),
                                  Label(id: "INBOX", name: "INBOX", type: "system", accountId: b)])
        try await s.upsertThreads([Thread(id: "T", accountId: a), Thread(id: "T", accountId: b)])
        try await s.upsertMessages([
            Message(id: "M", threadId: "T", sender: "a@x.com", toRecipients: "me@self.com",
                    subject: "Hi", internalDate: Date(timeIntervalSince1970: 1), accountId: a),
            Message(id: "M", threadId: "T", sender: "b@x.com", toRecipients: "me2@self.com",
                    subject: "Hi", internalDate: Date(timeIntervalSince1970: 2), accountId: b),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M", labelId: "INBOX", accountId: a),
                                         MessageLabel(messageId: "M", labelId: "INBOX", accountId: b)])
        try await s.setBody(MessageBody(messageId: "M", html: nil, plain: "A's body", accountId: a), messageID: "M")
        try await s.setBody(MessageBody(messageId: "M", html: nil, plain: "B's body", accountId: b), messageID: "M")

        let composing = FakeComposing()
        composing.nextReplyContext = ReplyContext(to: "b@x.com", cc: "", subject: "Re: Hi",
                                                  inReplyTo: "<M@x>", references: [], threadId: "T")
        let outbox = FakeOutboxing()
        let m = await ComposeModel(intent: .reply(parentID: "M", accountId: b), store: s,
                                   composing: composing, outbox: outbox)
        XCTAssertTrue(m.body.string.contains("B's body"), "quoted the wrong account's colliding copy")
        XCTAssertFalse(m.body.string.contains("A's body"), "quoted the wrong account's colliding copy")

        await m.sendAndArchive()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(m.archiveOnSendThreadID, "T")
        XCTAssertEqual(m.archiveOnSendAccountID, b, "archived the wrong account's colliding thread")
    }

    /// An ordinary Send must never archive. The host reads one value for both buttons, so nothing
    /// but `sendAndArchive` may set it.
    func testAnOrdinarySendArchivesNothing() async throws {
        let m = try await reply(FakeComposing(), FakeOutboxing())
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertNil(m.archiveOnSendThreadID)
    }

    /// Archiving mail because of a send that never happened is the one outcome this must not produce.
    func testAFailedSendArchivesNothing() async throws {
        let ob = FakeOutboxing()
        ob.shouldThrow = true
        let m = try await reply(FakeComposing(), ob)
        await m.sendAndArchive()
        guard case .failed = m.sendState else { return XCTFail("expected a failed send") }
        XCTAssertNil(m.archiveOnSendThreadID)
    }

    /// A reply saved, closed and reopened is still a reply: it offers Send and Archive and archives its
    /// own thread, in its own account (founder, 2026-11-02: the button was missing on a reopened reply).
    /// Its draft lives in the SECOND account, so a fixture defaulting to the primary cannot pass it.
    func testAReopenedReplyDraftOffersItAndArchivesItsThread() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await s.upsertThreads([Thread(id: "T", accountId: "second")])
        try await s.upsertMessages([Message(id: "d1", threadId: "T", sender: "work@example.com",
            toRecipients: "jane@x.com", subject: "Re: Hi", internalDate: Date(timeIntervalSince1970: 2),
            accountId: "second")])
        try await s.setBody(MessageBody(messageId: "d1", html: nil, plain: "Thanks", accountId: "second"),
                            messageID: "d1")
        let c = FakeComposing()
        c.nextThreadingHeaders = ThreadingHeaders(inReplyTo: "<abc@x>", references: ["<abc@x>"])
        let m = await ComposeModel(intent: .editDraft(messageID: "d1", accountId: "second"), store: s,
                                   composing: c, outbox: FakeOutboxing())
        XCTAssertTrue(m.canSendAndArchive)
        await m.sendAndArchive()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(m.archiveOnSendThreadID, "T")
        XCTAssertEqual(m.archiveOnSendAccountID, "second")
    }

    /// A reopened draft that is NOT a reply (no In-Reply-To: a new message, or a forward) offers nothing.
    func testAReopenedNewOrForwardDraftDoesNotOfferIt() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T2")])
        for (id, subject) in [("dn", "Hello"), ("df", "Fwd: Hi")] {
            try await s.upsertMessages([Message(id: id, threadId: "T2", sender: "me@self.com",
                toRecipients: "jane@x.com", subject: subject, internalDate: Date(timeIntervalSince1970: 3))])
            try await s.setBody(MessageBody(messageId: id, html: nil, plain: "text"), messageID: id)
            let m = await ComposeModel(intent: .editDraft(messageID: id), store: s, composing: FakeComposing())
            XCTAssertFalse(m.canSendAndArchive, "\(subject): only a reply has a conversation to finish")
        }
    }

    /// There is no conversation to archive, so the control is not offered.
    func testANewMessageAndAForwardDoNotOfferIt() async throws {
        let s = try await store()
        let new = await ComposeModel(intent: .new(to: ""), store: s, composing: FakeComposing())
        XCTAssertFalse(new.canSendAndArchive)
        let fwd = await ComposeModel(intent: .forward(parentID: "m1"), store: s, composing: FakeComposing())
        XCTAssertFalse(fwd.canSendAndArchive, "forwarding is not replying")
    }

    /// A second tap reaches `send()`, takes ITS early return, sees `.sending` and clears the thread
    /// the first tap recorded — so the first send lands with nothing to archive. `.disabled` on the
    /// button only closes this after a render pass, which is why `send()` carries the same guard.
    func testADoubleTapStillArchives() async throws {
        let ob = FakeOutboxing()
        let gate = SendGate()
        let m = try await reply(FakeComposing(), ob)
        ob.gate = gate

        let first = Task { await m.sendAndArchive() }
        guard await ComposeModelTests.gateEntered(gate) else {
            await gate.release(); await first.value
            return XCTFail("the first send never reached the outbox")
        }
        await m.sendAndArchive()          // the second tap, while the first is in flight
        await gate.release()
        await first.value

        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(m.archiveOnSendThreadID, "T", "the second tap cancelled the first tap's archive")
    }

    /// The ordering that makes it work at all. `send()` awaits AFTER publishing `.queued`, so the
    /// host's `.onChange` can run inside that window; the thread must already be recorded by then.
    /// Recording it after `await send()` returns passes every other test in this file and loses the
    /// archive roughly half the time in the app.
    func testTheThreadIsRecordedBeforeTheSendIsPublished() async throws {
        let ob = FakeOutboxing()
        let gate = SendGate()
        ob.gate = gate
        let m = try await reply(FakeComposing(), ob)

        let sending = Task { await m.sendAndArchive() }
        guard await ComposeModelTests.gateEntered(gate) else {
            await gate.release(); await sending.value
            return XCTFail("the send never reached the outbox")
        }
        XCTAssertEqual(m.sendState, .sending)
        XCTAssertEqual(m.archiveOnSendThreadID, "T",
                       "the thread was not recorded until after the send finished")
        await gate.release()
        await sending.value
    }
}

/// The unsaved-draft prompt (founder, 2026-09-23: put it on the window close).
///
/// The alert itself needs a real window, so what is tested is the part with a defect in it: the
/// button list and the mapping back from `NSAlert`'s return codes, which answers by POSITION.
final class UnsavedDraftPromptTests: XCTestCase {
    func testItAsksAboutTheDraftRatherThanAboutVacation() {
        XCTAssertTrue(UnsavedDraftPrompt.title.lowercased().contains("draft"))
        XCTAssertFalse(UnsavedDraftPrompt.title.lowercased().contains("vacation"),
                       "the compose prompt is using the vacation pane's copy")
    }

    /// A draft can always be saved, so the compose guard always passes `canSave: true` and gets all
    /// three buttons. The mapping is shared with the vacation pane deliberately: written twice, the
    /// list and the switch drift and "Don't Save" starts running Cancel.
    func testTheThreeAnswersMapBackToTheRightButtons() {
        let titles = UnsavedChangesPrompt.buttons(canSave: true)
        XCTAssertEqual(titles, ["Save", "Cancel", "Don't Save"])

        let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        for (offset, expected) in [(0, UnsavedChangesAnswer.save),
                                   (1, .cancel),
                                   (2, .discard)] {
            let response = NSApplication.ModalResponse(rawValue: first + offset)
            XCTAssertEqual(UnsavedChangesPrompt.answer(forResponse: response, canSave: true), expected,
                           "button \(offset) (\(titles[offset])) ran the wrong action")
        }
    }

    /// An alert dismissed by a route nobody anticipated must never read as permission to discard.
    func testAnythingUnrecognisedIsCancel() {
        let stray = NSApplication.ModalResponse(rawValue: -12345)
        XCTAssertEqual(UnsavedChangesPrompt.answer(forResponse: stray, canSave: true), .cancel)
    }
}

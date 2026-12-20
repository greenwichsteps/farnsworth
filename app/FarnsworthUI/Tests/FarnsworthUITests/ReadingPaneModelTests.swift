import XCTest
@testable import FarnsworthUI
import MailStore

@MainActor
final class ReadingPaneModelTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "UNREAD", name: "UNREAD", type: "system"),
                                  Label(id: "DRAFT", name: "Drafts", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        return s
    }
    private func add(_ s: MailStore, id: String, date: TimeInterval,
                     plain: String, html: String? = nil, unread: Bool = false,
                     draft: Bool = false, trashed: Bool = false,
                     subject: String = "S") async throws {
        try await s.upsertMessages([Message(id: id, threadId: "T", sender: "a@x.com",
                                            subject: subject, snippet: "snip-\(id)",
                                            internalDate: Date(timeIntervalSince1970: date))])
        try await s.setBody(MessageBody(messageId: id, html: html, plain: plain), messageID: id)
        if unread { try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: "UNREAD")]) }
        if draft { try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: "DRAFT")]) }
        if trashed { try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: "TRASH")]) }
    }

    func testSingleMessageExpandedByDefault() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "hi")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.expanded, ["m1"])
    }

    func testDefaultExpandsLatestAndUnread() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one", unread: true)   // old but unread
        try await add(s, id: "m2", date: 2, plain: "two")                 // old, read
        try await add(s, id: "m3", date: 3, plain: "three")               // latest
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.expanded, ["m1", "m3"])   // latest + unread; m2 collapsed
    }

    func testToggleExpanded() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertFalse(model.expanded.contains("m1"))
        model.toggleExpanded("m1")
        XCTAssertTrue(model.expanded.contains("m1"))
        model.toggleExpanded("m1")
        XCTAssertFalse(model.expanded.contains("m1"))
    }

    func testRenderBodyPlainSplitsQuote() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "reply\n\nOn Mon, X wrote:\n> old")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        guard case .plain(let visible, let quoted) = model.messages.first?.body else {
            return XCTFail("expected plain body")
        }
        XCTAssertEqual(visible, "reply")
        XCTAssertNotNil(quoted)
    }

    /// GRE-275: ONE document per message, quote included; the email view folds it in place.
    func testRenderBodyHTMLIsOneDocument() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "fallback",
                      html: "<div>hi</div><blockquote type=\"cite\">old</blockquote>")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        guard case .html(let html) = model.messages.first?.body else {
            return XCTFail("expected html body")
        }
        XCTAssertTrue(html.contains("hi"))
        XCTAssertTrue(html.contains("old"), "the quote must stay in the document; the view folds it")
    }

    func testSnippetAndUnreadPopulated() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "hi", unread: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        let m = try XCTUnwrap(model.messages.first)
        XCTAssertEqual(m.snippet, "snip-m1")
        XCTAssertTrue(m.isUnread)
    }

    // GRE-291: the reading pane surfaces a received message's attachments (metadata from the store),
    // so they can be shown as chips and downloaded on demand.
    func testLoadPopulatesReceivedAttachments() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "see attached")
        try await s.upsertAttachment(Attachment(id: "att-1", messageId: "m1", filename: "report.pdf",
                                                mimeType: "application/pdf", size: 1234))
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        let m = try XCTUnwrap(model.messages.first)
        XCTAssertEqual(m.attachments.map(\.filename), ["report.pdf"])
        XCTAssertEqual(m.attachments.first?.mimeType, "application/pdf")
        XCTAssertEqual(m.attachments.first?.size, 1234)
        XCTAssertEqual(m.attachments.first?.id, "att-1")
    }

    func testLoadNoAttachmentsIsEmpty() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "no files here")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertTrue(try XCTUnwrap(model.messages.first).attachments.isEmpty)
    }

    func testLoadSkipsInlineAttachments() async throws {
        // Inline body images are stored with an `inline-` id (no real Gmail attachmentId), so the
        // download seam 404s on them. They belong to the body (GRE-188), not the chip strip — drop them
        // so they don't render as dead, un-downloadable chips.
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "body")
        try await s.upsertAttachment(Attachment(id: "inline-0", messageId: "m1", filename: "logo.png", mimeType: "image/png"))
        try await s.upsertAttachment(Attachment(id: "att-1", messageId: "m1", filename: "report.pdf", mimeType: "application/pdf"))
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(try XCTUnwrap(model.messages.first).attachments.map(\.filename), ["report.pdf"])
    }

    /// The founder found the per-message control still captioned "Move Draft to Trash" on a draft that
    /// was already in the Trash, which would have trashed something already there: the silent no-op the
    /// whole pair pattern exists to prevent. The caption is chosen from this flag.
    func testATrashedDraftKnowsItIsInTheTrash() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", draft: true, trashed: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID], showingTrash: true)
        let draft = try XCTUnwrap(model.messages.first { $0.id == "m2" })
        XCTAssertTrue(draft.isInTrash)
        XCTAssertTrue(draft.isDraft, "and it is still a draft, so it still carries the control")
    }

    func testAnUntrashedDraftDoesNotClaimToBeInTheTrash() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", draft: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertFalse(try XCTUnwrap(model.messages.first { $0.id == "m2" }).isInTrash)
    }

    /// The same flag has to be right in message mode, where the labels are read per message rather than
    /// from the thread's label sets.
    func testATrashedDraftKnowsItIsInTheTrashInMessageModeToo() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", draft: true, trashed: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.message("m2"), accounts: [Account.migratedID])
        XCTAssertTrue(try XCTUnwrap(model.messages.first).isInTrash)
    }

    // MARK: - GRE-477: a thread whose newest message is a draft opens nothing

    /// Founder report, 2026-09-18, reproduced from their own store (thread 1a0aaaad82341e30: one INBOX
    /// message plus one DRAFT reply). Excluding drafts left ONE openable message, which fell through to
    /// the single-message-thread branch and expanded the ORIGINAL full height, putting the draft they
    /// came for below the fold. A defect GRE-468 introduced.
    func testAThreadWhoseNewestMessageIsADraftSeedsNothingExpanded() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "the original")
        try await add(s, id: "m2", date: 2, plain: "my reply", draft: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.expanded, [], "the newest thing here is work to resume, not mail to read")
    }

    /// The single-message branch must still work for a thread that really does hold one message.
    func testAGenuineSingleMessageThreadStillExpands() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "alone")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.expanded, ["m1"])
    }

    /// The seed's UNREAD half must survive a trailing draft. Returning [] unconditionally left an unread
    /// reply collapsed with nothing to indicate which row to open (whole-branch review, 2026-09-18).
    func testATrailingDraftDoesNotSuppressUnreadMessages() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", unread: true)
        try await add(s, id: "m3", date: 3, plain: "my reply", draft: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.expanded, ["m2"], "the unread message opens; the draft still does not")
    }

    /// A draft that is NOT the newest leaves the seed alone: the newest readable message still opens.
    func testADraftThatIsNotTheNewestDoesNotSuppressTheSeed() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one", draft: true)
        try await add(s, id: "m2", date: 2, plain: "two")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.expanded, ["m2"])
    }

    /// A trashed draft is not in the conversation at all, so it cannot suppress the seed either. This is
    /// the interaction between the two GRE-476 changes, and it is the case right after you throw a draft
    /// away: the thread must go back to opening its newest real message.
    func testTrashingTheNewestDraftRestoresTheNormalSeed() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "the original")
        try await add(s, id: "m2", date: 2, plain: "my reply", draft: true, trashed: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.expanded, ["m1"])
    }

    // MARK: - GRE-476: a trashed message leaves the conversation

    /// The whole reason the trash route works at all. Gmail keeps BOTH labels on a trashed draft
    /// (`["DRAFT", "TRASH"]`, probed against the live account 2026-09-18), and `messages(inThread:)`
    /// has no TRASH filter, so without this the trashed draft would keep rendering its Draft badge and
    /// the action would look completely dead.
    func testATrashedDraftLeavesTheConversation() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", draft: true, trashed: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.messages.map(\.id), ["m1"])
    }

    /// Not draft-specific: message-level trash has existed since GRE-448 and a trashed ORDINARY message
    /// stayed in the thread too. One filter fixes both (founder decision, 2026-09-18).
    func testATrashedOrdinaryMessageLeavesTheConversation() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", trashed: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.messages.map(\.id), ["m1"])
    }

    /// A fully trashed thread opened from ANYWHERE else must still render rather than showing an empty
    /// pane, so the non-Trash direction keeps its fallback.
    func testAFullyTrashedThreadStillShowsItsMessages() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one", trashed: true)
        try await add(s, id: "m2", date: 2, plain: "two", trashed: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2"])
    }

    // MARK: - GRE-476: in the Trash mailbox the rule inverts

    /// The defect the founder hit within hours of the first cut. Trash lists this thread BECAUSE m2 is
    /// trashed, so showing m1 means the pane displays the one message that is not in the trash and hides
    /// the only one that is.
    func testTheTrashMailboxShowsTheTrashedMessageNotItsSiblings() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", draft: true, trashed: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID], showingTrash: true)
        XCTAssertEqual(model.messages.map(\.id), ["m2"])
    }

    /// The mirror of the other fallback: a thread with nothing trashed, reached from Trash (a stale row,
    /// or an untrash that has just landed), must not render an empty pane.
    func testAThreadWithNothingTrashedStillRendersFromTrash() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID], showingTrash: true)
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2"])
    }

    /// A `.message` target is one message the user asked for by id (GRE-448 non-threaded mode). Filtering
    /// it would blank the pane for every message opened from Trash.
    func testAMessageTargetIsNeverFilteredByTrash() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", trashed: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.message("m2"), accounts: [Account.migratedID])
        XCTAssertEqual(model.messages.map(\.id), ["m2"])
    }

    /// The subject comes from the oldest message SHOWN, so filtering the oldest away does not leave the
    /// header describing a message that is no longer in the conversation.
    /// Distinct subjects on purpose. The fixture used to hardcode "S" on every message, which made this
    /// assertion unfalsifiable: reading the subject from the oldest message of ALL rather than the
    /// oldest SHOWN passed either way (whole-branch review, 2026-09-18).
    func testTheSubjectComesFromTheOldestShownMessage() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one", trashed: true, subject: "trashed original")
        try await add(s, id: "m2", date: 2, plain: "two", subject: "the reply")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.messages.map(\.id), ["m2"])
        XCTAssertEqual(model.subject, "the reply")
    }

    /// The optimistic half of the trash action: the row goes as soon as the user confirms, without a
    /// full `load` that would re-seed `expanded` and collapse everything they had open.
    func testRemoveMessageDropsItAndItsViewState() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", draft: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        model.setAllExpanded(true)
        XCTAssertTrue(model.expanded.contains("m2"))
        model.removeMessage("m2")
        XCTAssertEqual(model.messages.map(\.id), ["m1"])
        XCTAssertFalse(model.expanded.contains("m2"))
        XCTAssertFalse(model.revealed.contains("m2"), "a removed message must not stay unfolded either")
        XCTAssertTrue(model.expanded.contains("m1"), "removing one message leaves the rest open")
    }

    // MARK: - GRE-468: a draft in a conversation is a draft, not a sent message

    func testADraftInAThreadIsMarkedFromItsLabel() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", draft: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        let draft = try XCTUnwrap(model.messages.first { $0.id == "m2" })
        XCTAssertTrue(draft.isDraft)
        XCTAssertFalse(draft.isSent, "a draft is not a sent message, which is exactly the confusion")
    }

    func testAnOrdinaryMessageIsNotADraft() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", draft: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        let normal = try XCTUnwrap(model.messages.first { $0.id == "m1" })
        XCTAssertFalse(normal.isDraft)
    }

    func testADraftIsMarkedInMessageModeToo() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", draft: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.message("m2"), accounts: [Account.migratedID])
        XCTAssertTrue(try XCTUnwrap(model.messages.first).isDraft)
    }

    /// defaultExpanded inserts the LAST message, and a draft reply is usually the newest. Without
    /// excluding drafts the badge would ship on a row that opens itself.
    func testADraftIsNeverSeededExpanded() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "one")
        try await add(s, id: "m2", date: 2, plain: "two", draft: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertFalse(model.expanded.contains("m2"))
    }

    func testALoneDraftIsNotSeededExpandedEither() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, plain: "solo", draft: true)
        let model = ReadingPaneModel(store: s)
        await model.load(.message("m1"), accounts: [Account.migratedID])
        XCTAssertFalse(model.expanded.contains("m1"),
                       "the single-message branch of defaultExpanded must exclude drafts too")
    }
}

/// GRE-523: Reply, Forward and the Gmail link on a LIST row act on the message the pane's own Reply
/// would, without opening the row. Every case is asserted against a real `load` of the same thread, so
/// the two cannot drift: the fixtures force the `shown` filter's branch (a trashed newest message,
/// inverted in the Trash mailbox), which a sort-only lookup would get wrong.
@MainActor
final class NewestShownMessageTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "TRASH", name: "Trash", type: "system"),
                                  Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        return s
    }
    private func add(_ s: MailStore, id: String, date: TimeInterval, trashed: Bool = false,
                     draft: Bool = false) async throws {
        try await s.upsertMessages([Message(id: id, threadId: "T", sender: "a@x.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: date))])
        if trashed { try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: "TRASH")]) }
        if draft { try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: "DRAFT")]) }
    }

    /// What the pane replies to: its newest answerable message after a load.
    private func paneNewest(_ s: MailStore, _ target: MailTarget, showingTrash: Bool) async -> String? {
        let pane = ReadingPaneModel(store: s)
        await pane.load(target, accounts: [Account.migratedID], showingTrash: showingTrash)
        return pane.newestAnswerable?.id
    }

    /// Review 2026-09-28 (U1): a thread whose newest message is your own autosaved draft reply. Reply
    /// answered the DRAFT, quoting your unfinished text, from the list and from the toolbar alike.
    /// Both now answer the newest message that is not a draft, as Gmail does.
    func testReplyAnswersTheNewestMessageThatIsNotADraft() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1)
        try await add(s, id: "m2", date: 2, draft: true)
        let found = await ReadingPaneModel(store: s).newestAnswerableMessage(of: .thread("T"), showingTrash: false)
        XCTAssertEqual(found?.id, "m1")
        let pane = await paneNewest(s, .thread("T"), showingTrash: false)
        XCTAssertEqual(pane, "m1", "the toolbar's Reply must agree with the list's")
    }

    /// A thread of nothing but drafts has nothing to answer.
    func testAThreadOfOnlyDraftsHasNothingToAnswer() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, draft: true)
        let found = await ReadingPaneModel(store: s).newestAnswerableMessage(of: .thread("T"), showingTrash: false)
        XCTAssertNil(found)
    }

    func testATrashedNewestMessageIsSkippedOutsideTheTrash() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1)
        try await add(s, id: "m2", date: 2, trashed: true)
        let found = await ReadingPaneModel(store: s).newestAnswerableMessage(of: .thread("T"), showingTrash: false)
        XCTAssertEqual(found, MessageRef(accountId: Account.migratedID, id: "m1"))
        let pane = await paneNewest(s, .thread("T"), showingTrash: false)
        XCTAssertEqual(found?.id, pane)
    }

    func testInTheTrashTheTrashedMessageIsTheOneAnswered() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1, trashed: true)
        try await add(s, id: "m2", date: 2)
        let found = await ReadingPaneModel(store: s).newestAnswerableMessage(of: .thread("T"), showingTrash: true)
        XCTAssertEqual(found?.id, "m1")
        let pane = await paneNewest(s, .thread("T"), showingTrash: true)
        XCTAssertEqual(found?.id, pane)
    }

    func testAMessageTargetIsItself() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1)
        try await add(s, id: "m2", date: 2)
        let found = await ReadingPaneModel(store: s).newestAnswerableMessage(of: .message("m1"), showingTrash: false)
        XCTAssertEqual(found, MessageRef(accountId: Account.migratedID, id: "m1"))
    }

    /// Asking must not change what the pane shows: it is a query, not a load.
    func testAskingLeavesThePaneAlone() async throws {
        let s = try await store()
        try await add(s, id: "m1", date: 1)
        let pane = ReadingPaneModel(store: s)
        _ = await pane.newestAnswerableMessage(of: .thread("T"), showingTrash: false)
        XCTAssertNil(pane.target)
        XCTAssertTrue(pane.messages.isEmpty)
    }
}

/// GRE-588: an attachment's name is the sender's to choose, so it cannot reorder itself or hide characters.
final class AttachmentShownNameTests: XCTestCase {
    func testHiddenAndDirectionCharactersAreRemoved() {
        XCTAssertEqual(ReadingAttachment.shownName("invoice\u{202E}fdp.exe"), "invoicefdp.exe")
        XCTAssertEqual(ReadingAttachment.shownName("a\u{0007}b\u{200B}c.pdf"), "abc.pdf")
        XCTAssertEqual(ReadingAttachment.shownName("../../etc/passwd"), "....etcpasswd")
        XCTAssertEqual(ReadingAttachment.shownName("Lee’s notes.txt"), "Lee’s notes.txt")
        XCTAssertEqual(ReadingAttachment.shownName(nil), "attachment")
        XCTAssertEqual(ReadingAttachment.shownName("\u{202E}"), "attachment")
    }
}

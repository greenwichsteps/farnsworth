import XCTest
@testable import FarnsworthUI
import MailStore
import GRDB
import Foundation

/// What `ReadingPaneModel.refreshMessages()` must still bring into the OPEN conversation (perf P2,
/// 2026-10-14). It runs on every sync tick and after every compose autosave, and it used to re-read
/// and re-render every body in the thread before finding out whether anything had changed. These pin
/// what reaches the pane, so a cheaper refresh cannot drop any of it:
/// - an arrival, and a departure (also in `LiveConversationTests`);
/// - a body that was loading, or never fetched, and lands;
/// - read, star, spam and label changes on messages already shown;
/// - the user's own draft appearing, being replaced on autosave, and being filled in by the sync;
/// - and none of another account's mail, on colliding ids.
@MainActor
final class PaneRefreshBehaviourTests: XCTestCase {
    private let a = Account.migratedID
    private let b = "second"

    /// Thread T: m1 (body stored), m2 (body stored), m3 (no body stored).
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["UNREAD", "INBOX", "STARRED", "SPAM", "DRAFT", "TRASH"]
            .map { Label(id: $0, name: $0, type: "system") }
            + [Label(id: "Label_1", name: "Work", type: "user")])
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "T", sender: "a@x.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "T", sender: "b@x.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "m3", threadId: "T", sender: "c@x.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 3)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "UNREAD")])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "body one"), messageID: "m1")
        try await s.setBody(MessageBody(messageId: "m2", html: nil, plain: "body two"), messageID: "m2")
        return s
    }

    private func arrive(_ s: MailStore, _ id: String, at date: TimeInterval, sender: String? = "new@x.com",
                        labels: [String] = [], accountId: String = Account.migratedID) async throws {
        try await s.upsertMessages([Message(id: id, threadId: "T", sender: sender, subject: "S",
                                            internalDate: Date(timeIntervalSince1970: date),
                                            accountId: accountId)])
        try await s.upsertMessageLabels(labels.map { MessageLabel(messageId: id, labelId: $0, accountId: accountId) })
    }

    private func body(_ model: ReadingPaneModel, _ id: String) -> RenderBody? { model.message(id)?.body }

    // MARK: Bodies

    /// A body being fetched stays `.loading` through a refresh that rebuilds the conversation, and
    /// once `fillBodies` has rendered it, a later refresh keeps the rendered body.
    func testALoadingBodyStaysLoadingThroughARefreshAndKeepsItsFill() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a], loadingBodies: ["m3"])
        XCTAssertEqual(body(model, "m3"), .loading)

        try await arrive(s, "m4", at: 4)
        await model.refreshMessages()
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2", "m3", "m4"])
        XCTAssertEqual(body(model, "m3"), .loading, "still being fetched")

        try await s.setBody(MessageBody(messageId: "m3", html: nil, plain: "fetched"), messageID: "m3")
        await model.fillBodies(["m3"], for: .thread("T"))
        XCTAssertEqual(body(model, "m3"), .plain(visible: "fetched", quoted: nil))

        try await arrive(s, "m5", at: 5)
        await model.refreshMessages()
        XCTAssertEqual(body(model, "m3"), .plain(visible: "fetched", quoted: nil), "the fill survives")
        XCTAssertEqual(body(model, "m1"), .plain(visible: "body one", quoted: nil))
    }

    /// A message the open flow never fetched (one a sync brought in, say) draws empty; when its body is
    /// stored later, the next refresh that rebuilds the conversation shows it.
    func testABodyStoredLaterShowsOnTheNextRebuild() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a])
        XCTAssertEqual(body(model, "m3"), .plain(visible: "", quoted: nil))

        try await s.setBody(MessageBody(messageId: "m3", html: nil, plain: "late"), messageID: "m3")
        try await arrive(s, "m4", at: 4)
        await model.refreshMessages()

        XCTAssertEqual(body(model, "m3"), .plain(visible: "late", quoted: nil))
    }

    /// A fetch that saved nothing says so (`.unavailable`), and a later rebuild does not turn that back
    /// into an empty message that looks like mail with nothing in it.
    func testAnUnavailableBodyStaysUnavailableThroughARebuild() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a], loadingBodies: ["m3"])
        await model.fillBodies(["m3"], for: .thread("T"))   // the fetch saved nothing
        XCTAssertEqual(body(model, "m3"), .unavailable)

        try await arrive(s, "m4", at: 4)
        await model.refreshMessages()

        XCTAssertEqual(body(model, "m3"), .unavailable)
    }

    /// A body that lands WHILE a rebuild is in flight: the rebuild read the store before it was saved,
    /// `fillBodies` rendered it meanwhile, and the rebuild's commit must not put `.loading` back.
    func testAFillDuringARebuildIsNotUndone() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a], loadingBodies: ["m3"])
        try await arrive(s, "m4", at: 4)
        let gate = CommitGate()
        model.beforeCommit = { @MainActor point in if point == .threadState { await gate.holdIfArmed() } }

        let held = Task { await model.refreshMessages() }
        await waitUntilHeld(gate)
        try await s.setBody(MessageBody(messageId: "m3", html: nil, plain: "fetched"), messageID: "m3")
        await model.fillBodies(["m3"], for: .thread("T"))
        gate.release()
        await held.value

        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2", "m3", "m4"])
        XCTAssertEqual(body(model, "m3"), .plain(visible: "fetched", quoted: nil))
    }

    /// The same race when the fetch FAILS: `fillBodies` says `.unavailable` while the rebuild is held,
    /// and the rebuild's `.loading` must not replace it, since nothing would ever fill it again.
    func testAFailedFillDuringARebuildStaysUnavailable() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a], loadingBodies: ["m3"])
        try await arrive(s, "m4", at: 4)
        let gate = CommitGate()
        model.beforeCommit = { @MainActor point in if point == .threadState { await gate.holdIfArmed() } }

        let held = Task { await model.refreshMessages() }
        await waitUntilHeld(gate)
        await model.fillBodies(["m3"], for: .thread("T"))   // the fetch saved nothing
        XCTAssertEqual(body(model, "m3"), .unavailable)
        gate.release()
        await held.value

        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2", "m3", "m4"])
        XCTAssertEqual(body(model, "m3"), .unavailable)
    }

    /// A message with a STORED body rebuilt because its row changed, while `fillBodies` re-renders it
    /// (an inline-image refetch, say): the fill is newer than the rebuild's read and must win.
    func testARefillDuringARowChangeRebuildWins() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Ann <a@x.com>", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await arrive(s, "m4", at: 4)
        let gate = CommitGate()
        model.beforeCommit = { @MainActor point in if point == .threadState { await gate.holdIfArmed() } }

        let held = Task { await model.refreshMessages() }
        await waitUntilHeld(gate)
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "refetched"), messageID: "m1")
        await model.fillBodies(["m1"], for: .thread("T"))
        gate.release()
        await held.value

        XCTAssertEqual(model.message("m1")?.sender, "Ann", "the row change still lands")
        XCTAssertEqual(body(model, "m1"), .plain(visible: "refetched", quoted: nil))
    }

    // MARK: Flags and chips

    /// `isSent` and `isDraft` are `let`s on a shown message, so a flip must rebuild it. (`isInTrash`
    /// flipping takes the message out of the shown set instead: `testAMessageTrashedElsewhereLeaves`.)
    func testSentAndDraftFlipsRebuildAShownMessage() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a])
        XCTAssertEqual(model.message("m1")?.isSent, false)
        XCTAssertEqual(model.message("m2")?.isDraft, false)

        try await s.upsertLabels([Label(id: "SENT", name: "SENT", type: "system")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "SENT"),
                                         MessageLabel(messageId: "m2", labelId: "DRAFT")])
        try await arrive(s, "m4", at: 4)
        await model.refreshMessages()

        XCTAssertEqual(model.message("m1")?.isSent, true)
        XCTAssertEqual(model.message("m2")?.isDraft, true)
    }

    /// The point of the change: a refresh that finds the same ids reads no body at all, and one that
    /// finds an arrival reads only the new message's body, not every body.
    func testARefreshReadsOnlyTheBodiesItNeeds() async throws {
        let reads = BodyReadCounter()
        var config = Configuration()
        config.prepareDatabase { db in
            db.trace(options: .statement) { event in
                if case .statement(let st) = event, st.sql.contains("message_body"),
                   st.sql.hasPrefix("SELECT") { reads.hit(st.sql) }
            }
        }
        let s = try MailStore(DatabaseQueue(configuration: config))
        try await s.upsertLabels(["UNREAD", "INBOX"].map { Label(id: $0, name: $0, type: "system") })
        try await s.upsertThreads([Thread(id: "T")])
        for i in 1...5 {
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "T", sender: "a@x.com", subject: "S",
                                                internalDate: Date(timeIntervalSince1970: Double(i)))])
            try await s.setBody(MessageBody(messageId: "m\(i)", html: "<p>hi</p>", plain: nil), messageID: "m\(i)")
        }
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a])

        reads.reset()
        await model.refreshMessages()
        XCTAssertEqual(reads.count, 0, "nothing changed, so no body is read")

        try await arrive(s, "m6", at: 6)
        reads.reset()
        await model.refreshMessages()
        XCTAssertEqual(model.messages.count, 6)
        XCTAssertEqual(reads.count, 1, "only the arrival's body is read")
    }

    /// Read, star, spam and label changes, and a rewritten row, on messages already shown reach the
    /// pane with the rebuild, even with no `reloadThreadState` in between (the autosave path calls none).
    func testFlagsAndChipsOfShownMessagesAreCurrentAfterARebuild() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a])
        XCTAssertEqual(model.message("m1")?.isStarred, false)
        XCTAssertEqual(model.message("m2")?.isUnread, true)
        XCTAssertEqual(model.labelChips.map(\.id), ["INBOX"])

        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "STARRED"),
                                         MessageLabel(messageId: "m1", labelId: "Label_1"),
                                         MessageLabel(messageId: "m2", labelId: "SPAM")])
        try await s.removeLabel("UNREAD", fromMessage: "m2", accountId: a)
        // The sync rewrites m1's row (a display name it now has) without touching its stored body.
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Ann <a@x.com>", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await arrive(s, "m4", at: 4)
        await model.refreshMessages()

        XCTAssertEqual(model.message("m1")?.isStarred, true)
        XCTAssertEqual(model.message("m1")?.sender, "Ann")
        XCTAssertEqual(model.message("m1")?.body, .plain(visible: "body one", quoted: nil))
        XCTAssertEqual(model.message("m2")?.isUnread, false)
        XCTAssertEqual(model.message("m2")?.isInSpam, true)
        XCTAssertEqual(model.message("m2")?.imagePolicy, .embeddedOnly)
        XCTAssertEqual(model.labelChips.map(\.id), ["INBOX", "Label_1"])
    }

    /// A message trashed elsewhere leaves the conversation (it is not shown outside Trash).
    func testAMessageTrashedElsewhereLeaves() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a])

        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "TRASH")])
        await model.refreshMessages()

        XCTAssertEqual(model.messages.map(\.id), ["m1", "m3"])
    }

    // MARK: Drafts

    /// The user's own draft: it appears when first saved, a re-save (which Gmail gives a NEW message
    /// id) appears beside it until the sync removes the superseded one, and the sync filling in the
    /// sender on the same id shows on the next rebuild.
    func testTheUsersDraftAppearsIsReplacedAndIsFilledIn() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a])

        try await arrive(s, "d1", at: 10, sender: nil, labels: ["DRAFT"])
        await model.refreshMessages()
        XCTAssertEqual(model.messages.last?.id, "d1")
        XCTAssertEqual(model.message("d1")?.isDraft, true)

        try await arrive(s, "d2", at: 11, sender: nil, labels: ["DRAFT"])
        await model.refreshMessages()
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2", "m3", "d1", "d2"])

        try await s.deleteMessages(ids: ["d1"])
        await model.refreshMessages()
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2", "m3", "d2"])
        XCTAssertEqual(model.message("d2")?.senderAddress, "")

        // The sync ingests d2 with its sender filled in, and a reply arrives with it.
        try await arrive(s, "d2", at: 11, sender: "me@x.com", labels: ["DRAFT"])
        try await arrive(s, "m4", at: 12)
        await model.refreshMessages()
        XCTAssertEqual(model.message("d2")?.senderAddress, "me@x.com")
        XCTAssertEqual(model.message("d2")?.isDraft, true)
    }

    /// The founder's case (2026-11-02, GRE-543): the draft's own local copy has no sender yet; the sync
    /// then fills it in with NOTHING arriving alongside, so the conversation's ids are unchanged. The
    /// pane showed "?" and no name until the conversation was reselected.
    func testADraftFilledInWithNoArrivalShowsItsSender() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a])
        try await arrive(s, "d1", at: 10, sender: nil, labels: ["DRAFT"])
        await model.refreshMessages()
        XCTAssertEqual(model.message("d1")?.senderAddress, "")

        try await arrive(s, "d1", at: 10, sender: "Lee Wang <me@x.com>", labels: ["DRAFT"])
        await model.refreshMessages()
        XCTAssertEqual(model.message("d1")?.senderAddress, "me@x.com")
        XCTAssertEqual(model.message("d1")?.sender, "Lee Wang")
    }

    /// The same for any shown message: a row that changes under the same id is rebuilt, and only it.
    func testARowChangedUnderTheSameIdIsRebuilt() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a])
        let before = model.message("m2")
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Ann <a@x.com>", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        await model.refreshMessages()
        XCTAssertEqual(model.message("m1")?.sender, "Ann")
        XCTAssertEqual(model.message("m2"), before, "an unchanged message is left as it was")
    }

    // MARK: Single message

    /// With threading off the pane shows one message; it leaves when that message is deleted.
    func testASingleMessageThatIsDeletedLeaves() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.message("m2"), accounts: [a])
        XCTAssertEqual(model.messages.map(\.id), ["m2"])

        await model.refreshMessages()
        XCTAssertEqual(model.messageRefreshCommits, 0)

        try await s.deleteMessages(ids: ["m2"])
        await model.refreshMessages()
        XCTAssertEqual(model.messages.map(\.id), [])
    }

    // MARK: State kept

    /// What the reader has done to a shown message (expanded it, loaded its images) survives a rebuild.
    func testExpansionAndLoadedImagesSurviveARebuild() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [a])
        model.setAllExpanded(true)
        model.loadImages(messageID: "m1")

        try await arrive(s, "m4", at: 4)
        await model.refreshMessages()

        XCTAssertEqual(model.expanded, ["m1", "m2", "m3"])
        XCTAssertEqual(model.message("m1")?.imagePolicy, .remoteAllowed)
    }

    // MARK: Two accounts

    /// Account B holds the same thread and message ids with different content. An arrival in B never
    /// reaches A's pane, and an arrival in A renders A's own body, not B's.
    func testAnotherAccountsMailNeverReachesThePane() async throws {
        let s = try await store()
        try await s.upsertAccount(Account(id: a, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@example.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: b)])
        try await s.upsertThreads([Thread(id: "T", accountId: b)])
        let model = ReadingPaneModel(store: s)
        await model.load(.thread(account: a, id: "T"), accounts: [a, b])

        try await arrive(s, "x1", at: 5, accountId: b)
        await model.refreshMessages()
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2", "m3"])
        XCTAssertEqual(model.messageRefreshCommits, 0)

        try await arrive(s, "m4", at: 4, accountId: b)
        try await s.setBody(MessageBody(messageId: "m4", html: nil, plain: "B's body", accountId: b), messageID: "m4")
        try await arrive(s, "m4", at: 4, accountId: a)
        try await s.setBody(MessageBody(messageId: "m4", html: nil, plain: "A's body"), messageID: "m4")
        await model.refreshMessages()
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2", "m3", "m4"])
        XCTAssertEqual(body(model, "m4"), .plain(visible: "A's body", quoted: nil))
        XCTAssertEqual(model.message("m4")?.accountId, a)
    }
}

/// Counts body-table SELECTs from GRDB's trace callback, which runs on the database's own queue.
final class BodyReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func hit(_ sql: String) { lock.withLock { n += 1 } }
    func reset() { lock.withLock { n = 0 } }
    var count: Int { lock.withLock { n } }
}

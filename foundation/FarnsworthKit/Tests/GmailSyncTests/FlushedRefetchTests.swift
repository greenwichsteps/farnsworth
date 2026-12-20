import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

/// A message whose labels a delta could not take, because a local change to it was queued or was
/// being sent, is fetched again by the next delta once that change has reached Gmail (review
/// 1-sync-store #4 and #5). Every test uses a SECOND account, so the scoping is what is tested.
final class FlushedRefetchTests: XCTestCase {
    private let account = "second"

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: account, email: "b@example.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system", accountId: account),
                                  Label(id: "UNREAD", name: "Unread", type: "system", accountId: account)])
        try await s.upsertThreads([Thread(id: "T1", accountId: account)])
        try await s.upsertMessages([Message(id: "X", threadId: "T1", accountId: account)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "X", labelId: "INBOX", accountId: account),
                                         MessageLabel(messageId: "X", labelId: "UNREAD", accountId: account)])
        try await s.setHistoryId("100", accountId: account)
        return s
    }

    private func meta(_ labels: [String]) -> GmailMessageMeta {
        GmailMessageMeta(id: "X", threadId: "T1", labelIds: labels, snippet: "s",
                         internalDate: "1000", sizeEstimate: 1, payload: nil)
    }

    /// #4. Archived here while offline; on the phone the user reads it and archives it too. The delta
    /// that sees the phone's changes must leave X alone (the archive is still queued), and the archive,
    /// once sent, changes nothing in Gmail, so Gmail writes no history that would bring X back. Before,
    /// X stayed unread here for good.
    func testAMessageSkippedWhileItsChangeWasQueuedIsFetchedAgainOnceItIsSent() async throws {
        let s = try await store()
        let api = FakeGmailAPI()
        let engine = SyncEngine(api: api, store: s, accountId: account)
        try await s.archive(messageID: "X", accountId: account)
        api.messages = [meta([])]                                       // read and archived on the phone
        api.historyRecords = [GmailHistoryRecord(labelsRemoved: [.init(message: .init(id: "X"))])]
        try await engine.incrementalDelta()                             // X skipped: its archive is queued

        try await MutationFlusher(api: api, store: s, accountId: account).flush()
        api.historyRecords = []                                         // a no-op modify writes no history
        try await engine.incrementalDelta()

        let labels = try await s.labelIDs(forMessage: "X", accountId: account)
        XCTAssertEqual(labels, [], "the read on the phone was lost")
    }

    /// #5. The delta starts fetching X (archived earlier, so Gmail has it archived); while the fetch is
    /// in flight the user presses Undo and the put-back is sent. The fetched labels predate the Undo, so
    /// the ingest must not write them over it; the next delta fetches X again.
    func testAnUndoSentWhileADeltaFetchesIsNotOverwrittenByThatFetch() async throws {
        let s = try await store()
        try await s.removeLabel("UNREAD", fromMessage: "X", accountId: account)
        try await MutationFlusher(api: FakeGmailAPI(), store: s, accountId: account).flush()
        try await s.archive(messageID: "X", accountId: account)
        let api = FakeGmailAPI()
        let engine = SyncEngine(api: api, store: s, accountId: account)
        try await MutationFlusher(api: api, store: s, accountId: account).flush()   // the archive reaches Gmail
        api.messages = [meta([])]
        api.historyRecords = [GmailHistoryRecord(labelsRemoved: [.init(message: .init(id: "X"))])]
        let account = self.account
        api.duringNextMetadata = {
            try await s.applyLabelChange(messageID: "X", accountId: account, add: ["INBOX"], remove: [])
            try await MutationFlusher(api: api, store: s, accountId: account).flush()
        }

        try await engine.incrementalDelta()

        let afterDelta = try await s.labelIDs(forMessage: "X", accountId: account)
        XCTAssertEqual(afterDelta, ["INBOX"], "the delta wrote labels fetched before the Undo over it")

        api.messages = [meta(["INBOX"])]                                // Gmail as it is after the Undo
        api.historyRecords = []
        try await engine.incrementalDelta()
        let later = try await s.labelIDs(forMessage: "X", accountId: account)
        XCTAssertEqual(later, ["INBOX"])
    }
}

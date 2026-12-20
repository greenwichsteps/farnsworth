import XCTest
@testable import GmailSync
@testable import GmailAPI
@testable import MailStore

final class SyncEngineLabelTests: XCTestCase {
    // Build a metadata record with explicit labels (mirror SyncEngineTests' `meta`, plus labelIds).
    private func meta(_ id: String, thread: String, labels: [String]) -> GmailMessageMeta {
        GmailMessageMeta(id: id, threadId: thread, labelIds: labels, snippet: nil,
                         internalDate: "1000", sizeEstimate: nil, payload: nil)
    }

    func testDeltaRemovesLabelArchivedInGmail() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                      GmailLabel(id: "UNREAD", name: "Unread", type: "system")]
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX", "UNREAD"])]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()
        let inboxBefore = try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertEqual(inboxBefore.count, 1)   // starts in Inbox
        // Archived in Gmail: INBOX removed. History reports a labelRemoved; metadata no longer has INBOX.
        api.messages = [meta("M1", thread: "T1", labels: ["UNREAD"])]
        api.historyRecords = [GmailHistoryRecord(labelsRemoved: [.init(message: .init(id: "M1"))])]
        try await engine.incrementalDelta()
        let inboxAfter = try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        let unreadAfter = try await store.threadSummaries(inLabel: "UNREAD", accounts: [Account.migratedID])
        XCTAssertTrue(inboxAfter.isEmpty)      // dropped from Inbox
        XCTAssertEqual(unreadAfter.count, 1)   // UNREAD kept
    }

    func testDeltaDoesNotClobberUnflushedLocalArchive() async throws {
        let api = FakeGmailAPI()
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX"])]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()
        // User archives in-app: local INBOX removed + a pending mutation queued (flush hasn't landed).
        try await store.applyLabelChange(messageID: "M1", add: [], remove: ["INBOX"])
        let inboxAfterArchive = try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertTrue(inboxAfterArchive.isEmpty)
        // A delta re-ingests M1 while server STILL shows INBOX (flush not yet applied server-side).
        api.historyRecords = [GmailHistoryRecord(labelsAdded: [.init(message: .init(id: "M1"))])]
        try await engine.incrementalDelta()
        // Must NOT resurrect INBOX — the pending mutation owns M1's labels.
        let inboxAfterDelta = try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertTrue(inboxAfterDelta.isEmpty)
    }

    func testFullSyncEnrichesUserLabelColors() async throws {
        // GRE-217: list omits color, so fullSync fetches each USER label's full resource (getLabel) to
        // populate its color; system labels are never fetched (they have no color).
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                      GmailLabel(id: "Label_3", name: "Mercury", type: "user")]   // list: no color
        api.labelDetails["Label_3"] = GmailLabel(
            id: "Label_3", name: "Mercury", type: "user",
            color: .init(textColor: "#000000", backgroundColor: "#8e63ce"),
            messageListVisibility: "show", labelListVisibility: "labelShow")
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX", "Label_3"])]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()

        let stored = try await store.allLabels(accounts: [Account.migratedID])
        let mercury = try XCTUnwrap(stored.first { $0.id == "Label_3" })
        XCTAssertEqual(mercury.textColor, "#000000")
        XCTAssertEqual(mercury.bgColor, "#8e63ce")
        XCTAssertEqual(mercury.labelListVisibility, "labelShow")
        let inbox = try XCTUnwrap(stored.first { $0.id == "INBOX" })
        XCTAssertNil(inbox.bgColor)                          // system label: no color
        XCTAssertEqual(api.getLabelCalls, ["Label_3"])       // only the user label was enriched
    }

    /// Review 1-sync-store #6. Phase 1 fetched each user label's color one request after another
    /// before listing any mail, so 300 labels were 300 round trips on the first-run splash (and again on
    /// every `historyTooOld`). They now go a few at a time, and the label table comes out the same.
    func testPhaseOneFetchesLabelColorsAFewAtATime() async throws {
        let api = FakeGmailAPI()
        let users = (0..<12).map { GmailLabel(id: "Label_\($0)", name: "L\($0)", type: "user") }
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system")] + users
        for u in users {
            api.labelDetails[u.id] = GmailLabel(id: u.id, name: u.name, type: "user",
                                                color: .init(textColor: "#000000", backgroundColor: "#8e63ce"))
        }
        api.getLabelDelay = .milliseconds(20)
        let store = try MailStore()

        try await SyncEngine(api: api, store: store).initialSync()

        XCTAssertGreaterThan(api.getLabelPeak, 1, "the colors were still fetched one at a time")
        XCTAssertLessThanOrEqual(api.getLabelPeak, SyncEngine.labelColorWidth)
        let stored = try await store.allLabels(accounts: [Account.migratedID])
        XCTAssertEqual(stored.filter { $0.bgColor == "#8e63ce" }.count, 12)
    }

    func testFullSyncColorFetchFailureDoesNotAbortSync() async throws {
        // GRE-217: color enrichment is best-effort. A getLabel failure (transient 500) must NOT abort
        // the full sync — the label is still stored (from the list entry, no color) and messages still
        // ingest. Color is cosmetic; it should never gate core mail sync.
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                      GmailLabel(id: "Label_3", name: "Mercury", type: "user")]
        api.getLabelErrors["Label_3"] = .http(status: 500, body: "boom")
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX", "Label_3"])]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()   // must NOT throw despite the color fetch failing

        let stored = try await store.allLabels(accounts: [Account.migratedID])
        let mercury = try XCTUnwrap(stored.first { $0.id == "Label_3" })
        XCTAssertNil(mercury.bgColor)                                  // color unavailable, label kept
        let inbox = try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertEqual(inbox.count, 1)                                 // messages still ingested
    }

    func testFullSyncSelfHealsStaleLabel() async throws {
        let api = FakeGmailAPI()
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX"])]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()
        // Server drops INBOX; a second full sync must remove the stale local INBOX row.
        api.messages = [meta("M1", thread: "T1", labels: [])]
        try await engine.fullSync()
        let inboxAfter = try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertTrue(inboxAfter.isEmpty)
    }

    // MARK: - GRE-437: a label created in Gmail after the last full sync

    /// The headline bug. `message_label.labelId` is a NOT NULL FK to `label(id)`, and only `fullSync`
    /// ever refreshed the label table, so a user label created in Gmail afterwards was unknown locally
    /// and `replaceMessageLabels` threw FK 787 for any message carrying it.
    ///
    /// In the delta path that was survivable (the error propagated, the watermark was not advanced, it
    /// retried forever). In the SEARCH path it was not: `LiveSearch` wraps ingest in `try?`, but the
    /// thread and message rows have already committed in separate transactions, leaving a message with
    /// ZERO labels. It then shows in All Mail with no chips and is absent from the Inbox even though
    /// Gmail says INBOX, and nothing retries it, because the row exists and looks ingested.
    func testAMessageCarryingAnUnknownLabelStillKeepsItsOtherLabels() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system")]
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX"])]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()

        // A label created in Gmail AFTER that full sync, applied to M1. The local label table has never
        // heard of it, and `listLabels` is made to fail so the adoption path cannot rescue this: what is
        // under test here is the hard guarantee, not the nicety.
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX", "Label_99"])]
        api.listLabelsError = GmailError.http(status: 500, body: "boom")
        api.historyRecords = [GmailHistoryRecord(labelsAdded: [.init(message: .init(id: "M1"))])]

        try await engine.incrementalDelta()

        let labels = try await store.labelIDs(forMessage: "M1")
        XCTAssertEqual(labels, ["INBOX"], "the unknown label is dropped; the known ones survive")
        let inbox = try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertEqual(inbox.count, 1, "and the message is still in the Inbox, which was the real harm")
    }

    /// The nicety, and the reason dropping the association is not enough on its own: `fullSync` runs
    /// only on first launch, so a label dropped here would be dropped FOREVER. Ingest adopts a label it
    /// has never seen, so the association is written rather than lost.
    func testAnUnknownLabelIsAdoptedSoItsAssociationSurvives() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system")]
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX"])]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()

        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                      GmailLabel(id: "Label_99", name: "Mercury", type: "user")]
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX", "Label_99"])]
        api.historyRecords = [GmailHistoryRecord(labelsAdded: [.init(message: .init(id: "M1"))])]

        try await engine.incrementalDelta()

        let labels = try await store.labelIDs(forMessage: "M1")
        XCTAssertEqual(labels, ["INBOX", "Label_99"])
        let known = try await store.allLabels(accounts: [Account.migratedID]).map(\.id)
        XCTAssertTrue(known.contains("Label_99"), "and the label itself is now navigable in the sidebar")
    }

    /// Adoption touches ONLY the ids it has never seen.
    ///
    /// The first version of this test asserted that an existing label kept its colour, and measured
    /// vacuous: adopting every label would re-enrich each one through `getLabel`, so the colour survived
    /// either way and the test could not fail. The property that IS checkable, and the one that actually
    /// differs, is the work done: re-adopting a known label means a needless `getLabel` per user label
    /// on every delta that sees a new one. Asserting the call list fails under that mutation; asserting
    /// the colour did not.
    func testAdoptingANewLabelDoesNotRefetchTheOnesAlreadyKnown() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                      GmailLabel(id: "Label_1", name: "Mercury", type: "user")]
        api.labelDetails["Label_1"] = GmailLabel(id: "Label_1", name: "Mercury", type: "user",
                                               color: .init(textColor: "#ffffff", backgroundColor: "#8e63ce"))
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX", "Label_1"])]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()
        let before = try await store.allLabels(accounts: [Account.migratedID]).first { $0.id == "Label_1" }
        XCTAssertEqual(before?.bgColor, "#8e63ce", "precondition: the colour was enriched")

        api.getLabelCalls = []          // forget the full sync's enrichment
        api.labels.append(GmailLabel(id: "Label_2", name: "Venus", type: "user"))
        api.messages = [meta("M1", thread: "T1", labels: ["INBOX", "Label_1", "Label_2"])]
        api.historyRecords = [GmailHistoryRecord(labelsAdded: [.init(message: .init(id: "M1"))])]

        try await engine.incrementalDelta()

        XCTAssertEqual(api.getLabelCalls, ["Label_2"], "only the new label is fetched")
        let after = try await store.allLabels(accounts: [Account.migratedID]).first { $0.id == "Label_1" }
        XCTAssertEqual(after?.bgColor, "#8e63ce", "and the known one keeps the colour it already had")
    }
}

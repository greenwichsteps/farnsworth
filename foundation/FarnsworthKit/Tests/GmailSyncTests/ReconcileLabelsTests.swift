import XCTest
@testable import GmailSync
import GmailAPI
import MailStore

/// Bringing the local label table into line with Gmail (GRE-485).
///
/// `incrementalDelta` never lists labels, so a label created in Gmail web reached the app only by
/// accident: when some message happened to carry it. A brand-new EMPTY label was invisible for the
/// life of the install, and a DELETED one lingered in the sidebar and stayed offered as a Move to
/// destination whose id Gmail no longer has.
final class ReconcileLabelsTests: XCTestCase {
    private func engine(_ api: FakeGmailAPI) throws -> (SyncEngine, MailStore) {
        let store = try MailStore()
        return (SyncEngine(api: api, store: store), store)
    }

    func testALabelCreatedInGmailArrivesWithNoMessageCarryingIt() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                      GmailLabel(id: "Label_9", name: "Mercury", type: "user")]
        let (engine, store) = try engine(api)
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])

        try await engine.reconcileLabels()

        let ids = try await store.labelIDs(accountId: Account.migratedID)
        XCTAssertTrue(ids.contains("Label_9"), "an empty label stayed invisible until a message carried it")
    }

    /// The colour is why this cannot just upsert what `labels.list` returns.
    func testANewLabelIsColourEnriched() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                      GmailLabel(id: "Label_9", name: "Mercury", type: "user")]
        api.labelDetails["Label_9"] = GmailLabel(id: "Label_9", name: "Mercury", type: "user",
                                                 color: .init(textColor: "#ffffff", backgroundColor: "#8e63ce"))
        let (engine, store) = try engine(api)

        try await engine.reconcileLabels()

        let mercury = try await store.allLabels(accounts: [Account.migratedID]).first { $0.id == "Label_9" }
        XCTAssertEqual(mercury?.bgColor, "#8e63ce")
    }

    /// `labels.list` OMITS colour (get-only, GRE-217), so upserting its result verbatim would blank
    /// every colour `fullSync` enriched. The one call per tick would quietly grey out the sidebar.
    func testReconcilingDoesNotBlankAnExistingLabelsColour() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                      GmailLabel(id: "Label_9", name: "Mercury", type: "user")]   // no colour, as Gmail returns
        let (engine, store) = try engine(api)
        try await store.upsertLabels([Label(id: "Label_9", name: "Mercury", type: "user",
                                            textColor: "#ffffff", bgColor: "#8e63ce")])

        try await engine.reconcileLabels()

        let mercury = try await store.allLabels(accounts: [Account.migratedID]).first { $0.id == "Label_9" }
        XCTAssertEqual(mercury?.bgColor, "#8e63ce", "the reconcile blanked a colour full sync had enriched")
        XCTAssertEqual(mercury?.textColor, "#ffffff", "and blanked the other half of it")
        XCTAssertEqual(api.getLabelCalls, [], "and it re-fetched a label it already had")
    }

    /// A rename in Gmail used to need a full sync to show up.
    func testARenameInGmailReachesTheStore() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                      GmailLabel(id: "Label_9", name: "Mercury Redux", type: "user")]
        let (engine, store) = try engine(api)
        try await store.upsertLabels([Label(id: "Label_9", name: "Mercury", type: "user")])

        try await engine.reconcileLabels()

        let mercury = try await store.allLabels(accounts: [Account.migratedID]).first { $0.id == "Label_9" }
        XCTAssertEqual(mercury?.name, "Mercury Redux")
    }

    /// The mirror half, confirmed live: a deleted label lingered in the sidebar AND stayed offered as
    /// a Move to destination whose id Gmail no longer has, so using it would fail on the wire.
    func testALabelDeletedInGmailLeavesTheStoreWithItsAssociations() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system")]
        let (engine, store) = try engine(api)
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                      Label(id: "Label_9", name: "Gone", type: "user")])
        try await store.upsertThreads([Thread(id: "t1")])
        try await store.upsertMessages([Message(id: "m1", threadId: "t1",
                                                internalDate: Date(timeIntervalSince1970: 1))])
        try await store.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "Label_9")])

        try await engine.reconcileLabels()

        let ids = try await store.labelIDs(accountId: Account.migratedID)
        XCTAssertFalse(ids.contains("Label_9"), "a label Gmail no longer has stayed in the sidebar")
        let onMessage = try await store.labelIDs(forMessage: "m1")
        XCTAssertFalse(onMessage.contains("Label_9"), "its message association survived the cascade")
    }

    /// The destructive direction needs a floor. Gmail ALWAYS returns system labels, so an empty list
    /// means the call went wrong, not that the mailbox has none. Acting on it would delete every label
    /// row, and `message_label.labelId` cascades, so the whole mailbox would read as unfiled.
    func testAnEmptyListIsTreatedAsAFailureAndChangesNothing() async throws {
        let api = FakeGmailAPI()
        api.labels = []
        let (engine, store) = try engine(api)
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                      Label(id: "Label_9", name: "Mercury", type: "user")])

        try await engine.reconcileLabels()

        let ids = try await store.labelIDs(accountId: Account.migratedID)
        XCTAssertEqual(ids, ["INBOX", "Label_9"], "an empty label list wiped the store")
    }

    /// Visibility comes FROM the list result, unlike colour. Nothing covered these two fields, and
    /// `Label.init` defaults every optional, so dropping them from the merge compiled and passed
    /// while silently blanking both on every reconcile, for every label (review M5).
    func testVisibilityIsRefreshedFromGmail() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system"),
                      GmailLabel(id: "Label_9", name: "Mercury", type: "user",
                                 messageListVisibility: "show", labelListVisibility: "labelShow")]
        let (engine, store) = try engine(api)
        try await store.upsertLabels([Label(id: "Label_9", name: "Mercury", type: "user",
                                            messageListVisibility: "hide",
                                            labelListVisibility: "labelHide")])

        try await engine.reconcileLabels()

        let mercury = try await store.allLabels(accounts: [Account.migratedID]).first { $0.id == "Label_9" }
        XCTAssertEqual(mercury?.labelListVisibility, "labelShow", "a label unhidden in Gmail stayed hidden")
        XCTAssertEqual(mercury?.messageListVisibility, "show")
    }

    /// A failed call must not look like an empty mailbox. The floor is INBOX rather than merely
    /// non-empty, so a response that decoded into something structurally wrong is refused too.
    func testAListWithoutInboxIsTreatedAsAFailure() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "Label_9", name: "Mercury", type: "user")]   // no INBOX: impossible
        let (engine, store) = try engine(api)
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                      Label(id: "Label_7", name: "Other", type: "user")])

        try await engine.reconcileLabels()

        let ids = try await store.labelIDs(accountId: Account.migratedID)
        XCTAssertEqual(ids, ["INBOX", "Label_7"], "a structurally wrong response deleted real labels")
    }

    /// A transient `labels.list` failure must delete nothing. It throws rather than returning a short
    /// list, so the floor never sees it, and the caller treats it as a failed sync.
    func testAThrowingListDeletesNothing() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system")]
        api.listLabelsError = .http(status: 503, body: "")
        let (engine, store) = try engine(api)
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                      Label(id: "Label_9", name: "Mercury", type: "user")])

        do {
            try await engine.reconcileLabels()
            XCTFail("a 503 should surface, not be swallowed")
        } catch {}

        let ids = try await store.labelIDs(accountId: Account.migratedID)
        XCTAssertEqual(ids, ["INBOX", "Label_9"])
    }

    /// A system label absent from one response means the response was short, not that Gmail dropped
    /// it: the user cannot delete these. Acting on it is unrecoverable, because `message_label`
    /// cascades and `recategorize` needs its target present to satisfy the FK, so the category tabs
    /// would empty AND stop working. Found by probing the live account while staging a check.
    func testSystemLabelsAreNeverDeletedEvenWhenAbsentFromTheList() async throws {
        let api = FakeGmailAPI()
        api.labels = [GmailLabel(id: "INBOX", name: "Inbox", type: "system")]   // no categories
        let (engine, store) = try engine(api)
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                      Label(id: "CATEGORY_PERSONAL", name: "CATEGORY_PERSONAL", type: "system"),
                                      Label(id: "Label_9", name: "Gone", type: "user")])

        try await engine.reconcileLabels()

        let ids = try await store.labelIDs(accountId: Account.migratedID)
        XCTAssertTrue(ids.contains("CATEGORY_PERSONAL"), "a category the user cannot delete was deleted")
        XCTAssertFalse(ids.contains("Label_9"), "and the user label that IS gone survived")
    }
}

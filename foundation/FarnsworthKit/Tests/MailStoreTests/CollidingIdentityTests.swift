import XCTest
import GRDB
@testable import MailStore

/// Two accounts holding the SAME thread id `T` and message id `M` (GRE-205 scoping).
/// A = primary, subject "A mail", labels INBOX + UNREAD. B = "second", subject "B mail", labels INBOX + UNREAD + STARRED.
/// Every test acts on ONE side and asserts the other is untouched.
final class CollidingIdentityTests: XCTestCase {
    static let a = Account.migratedID
    static let b = "second"

    static func fixture() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@example.com", sortIndex: 1))
        var labels: [Label] = []
        for acct in [a, b] {
            for id in ["INBOX", "UNREAD", "STARRED", "TRASH", "SPAM", "DRAFT",
                       "CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS",
                       "CATEGORY_UPDATES", "CATEGORY_FORUMS"] {
                labels.append(Label(id: id, name: id, type: "system", accountId: acct))
            }
        }
        try await s.upsertLabels(labels)
        try await s.upsertThreads([Thread(id: "T", accountId: a), Thread(id: "T", accountId: b)])
        try await s.upsertMessages([
            Message(id: "M", threadId: "T", subject: "A mail", internalDate: Date(timeIntervalSince1970: 1), accountId: a),
            Message(id: "M", threadId: "T", subject: "B mail", internalDate: Date(timeIntervalSince1970: 2), accountId: b),
        ])
        // Written directly, not through `upsertMessageLabels`: until Task 2 that path ignores the
        // row's account and would put B's labels on A's message.
        try await s.dbWriter.write { db in
            for (acct, labels) in [(a, ["INBOX", "UNREAD"]), (b, ["INBOX", "UNREAD", "STARRED"])] {
                for l in labels {
                    try db.execute(sql: "INSERT INTO message_label (messageId, labelId, accountId) VALUES ('M', ?, ?)",
                                   arguments: [l, acct])
                }
            }
        }
        return s
    }

    static func labels(_ s: MailStore, _ acct: String) async throws -> Set<String> {
        try await s.dbWriter.read { db in
            Set(try String.fetchAll(db, sql: "SELECT labelId FROM message_label WHERE messageId = 'M' AND accountId = ?",
                                    arguments: [acct]))
        }
    }

    func testThreadSummariesCarryTheirAccount() async throws {
        let s = try await Self.fixture()
        let rows = try await s.threadSummaries(inLabel: "INBOX", accounts: [Self.a, Self.b])
        XCTAssertEqual(Set(rows.map { MessageRef(accountId: $0.accountId, id: $0.id) }),
                       [MessageRef(accountId: Self.a, id: "T"), MessageRef(accountId: Self.b, id: "T")])
        XCTAssertEqual(rows.first { $0.accountId == Self.b }?.subject, "B mail")
    }

    func testMessageSummariesCarryTheirAccount() async throws {
        let s = try await Self.fixture()
        let rows = try await s.messageSummaries(inLabel: "INBOX", accounts: [Self.a, Self.b])
        XCTAssertEqual(Set(rows.map(\.accountId)), [Self.a, Self.b])
    }

    func testArchivingBChangesOnlyB() async throws {
        let s = try await Self.fixture()
        try await s.archive(messageID: "M", accountId: Self.b)
        let a = try await Self.labels(s, Self.a), b = try await Self.labels(s, Self.b)
        XCTAssertTrue(a.contains("INBOX"), "A's message must keep INBOX")
        XCTAssertFalse(b.contains("INBOX"))
        let qa = try await s.pendingMutations(accountId: Self.a)
        let qb = try await s.pendingMutations(accountId: Self.b)
        XCTAssertTrue(qa.isEmpty, "nothing may be queued for A's Gmail")
        XCTAssertEqual(qb.map(\.messageId), ["M"])
    }

    func testDeltaIgnoresTheOtherAccountsLabels() async throws {
        let s = try await Self.fixture()
        // B carries STARRED, A does not: starring A is a real change for A.
        let delta = try await s.applyLabelChange(messageID: "M", accountId: Self.a, add: ["STARRED"], remove: [])
        XCTAssertEqual(delta.accountId, Self.a)
        XCTAssertEqual(delta.added, ["STARRED"], "the before-set must be A's labels, not B's")
    }

    func testToggleDecidesFromItsOwnAccount() async throws {
        let s = try await Self.fixture()
        // STARRED is on B only. Toggling A must turn it ON for A.
        let on = try await s.toggleLabel(messageID: "M", accountId: Self.a, labelID: "STARRED")
        XCTAssertTrue(on)
        let b = try await Self.labels(s, Self.b)
        XCTAssertTrue(b.contains("STARRED"), "B's star is untouched")
    }

    func testThreadToggleAndStarThreadStayInTheirAccount() async throws {
        let s = try await Self.fixture()
        let toggle = try await s.toggleLabel(threadID: "T", accountId: Self.a, labelID: "STARRED")
        XCTAssertTrue(toggle.turnedOn, "A's thread has no star; B's star must not count")
        let s2 = try await Self.fixture()
        let starred = try await s2.starThread("T", accountId: Self.a)
        XCTAssertEqual(starred, "M", "A's thread is unstarred, so starThread stars A's message")
    }

    func testTrashAndUntrashStayInTheirAccount() async throws {
        let s = try await Self.fixture()
        _ = try await s.trash(threadID: "T", accountId: Self.b)
        var a = try await Self.labels(s, Self.a)
        XCTAssertFalse(a.contains("TRASH"))
        _ = try await s.untrash(threadID: "T", accountId: Self.b)
        a = try await Self.labels(s, Self.a)
        let b = try await Self.labels(s, Self.b)
        XCTAssertFalse(b.contains("TRASH"))
        XCTAssertTrue(a.contains("INBOX"))
    }

    func testRecategorizeStaysInItsAccount() async throws {
        let s = try await Self.fixture()
        _ = try await s.recategorize(threadID: "T", accountId: Self.b, to: .social)
        let a = try await Self.labels(s, Self.a)
        XCTAssertFalse(a.contains("CATEGORY_SOCIAL"))
    }

    func testRevertRestoresOnlyItsAccount() async throws {
        let s = try await Self.fixture()
        try await s.revertLabelChange(messageID: "M", accountId: Self.b, add: ["STARRED"], remove: [])
        let a = try await Self.labels(s, Self.a), b = try await Self.labels(s, Self.b)
        XCTAssertFalse(b.contains("STARRED"))
        XCTAssertEqual(a, ["INBOX", "UNREAD"])
    }

    func testUpsertMessageLabelsHonoursTheRowsAccount() async throws {
        let s = try await Self.fixture()
        try await s.upsertMessageLabels([MessageLabel(messageId: "M", labelId: "SPAM", accountId: Self.b)])
        let a = try await Self.labels(s, Self.a)
        XCTAssertFalse(a.contains("SPAM"), "a row written for B must not land on A's colliding message")
    }

    func testReadsReturnOnlyTheirAccount() async throws {
        let s = try await Self.fixture()
        let bLabels = try await s.labelIDs(forMessage: "M", accountId: Self.b)
        XCTAssertTrue(bLabels.contains("STARRED"))
        let aLabels = try await s.labelIDs(forMessage: "M", accountId: Self.a)
        XCTAssertFalse(aLabels.contains("STARRED"))
        let aThread = try await s.labelIDs(inThread: "T", accountId: Self.a)
        XCTAssertFalse(aThread.contains("STARRED"))
        let starredA = try await s.messageIDs(inThread: "T", accountId: Self.a, withLabel: "STARRED")
        XCTAssertTrue(starredA.isEmpty)
        let unreadB = try await s.unreadMessageIDs(inThread: "T", accountId: Self.b)
        XCTAssertEqual(unreadB, ["M"])
        let withLabel = try await s.messages(withLabel: "STARRED", accountId: Self.a)
        XCTAssertTrue(withLabel.isEmpty)
        let thread = try await s.thread(id: "T", accountId: Self.b)
        XCTAssertEqual(thread?.accountId, Self.b)
    }

    func testBodyAndAttachmentsAreReadForTheirAccount() async throws {
        let s = try await Self.fixture()
        // The brief's snippet calls `MessageBody(messageId:plain:html:accountId:)`; the real
        // initialiser orders `html` before `plain` and `setBody` still takes the separate
        // `messageID:` parameter (see `MailStore.setBody`), so the call below matches those rather
        // than the guessed spelling. The assertion's intent (A sees no body, B sees its own) is
        // unchanged.
        try await s.setBody(MessageBody(messageId: "M", html: nil, plain: "B body", accountId: Self.b),
                            messageID: "M")
        let a = try await s.body(messageID: "M", accountId: Self.a)
        let b = try await s.body(messageID: "M", accountId: Self.b)
        XCTAssertNil(a, "A has no body cached; B's must not be returned for A")
        XCTAssertEqual(b?.plain, "B body")

        // An attachment row for B's colliding message "M" only; A's read must not see it.
        try await s.upsertAttachment(Attachment(id: "att1", messageId: "M", filename: "f.pdf", accountId: Self.b))
        let aAttachments = try await s.attachments(forMessage: "M", accountId: Self.a)
        let bAttachments = try await s.attachments(forMessage: "M", accountId: Self.b)
        XCTAssertTrue(aAttachments.isEmpty, "A has no attachment on the colliding message; B's must not be returned for A")
        XCTAssertEqual(bAttachments.map(\.id), ["att1"])
    }

    func testInlineImagesAreReadForTheirAccount() async throws {
        let s = try await Self.fixture()
        // An inline image row for B's colliding message "M" only; A's read must not see it.
        try await s.upsertInlineImage(InlineImage(messageId: "M", contentId: "cid1", mimeType: "image/png",
                                                  filePath: "/tmp/b.png", accountId: Self.b))
        let a = try await s.inlineImages(forMessage: "M", accountId: Self.a)
        let b = try await s.inlineImages(forMessage: "M", accountId: Self.b)
        XCTAssertTrue(a.isEmpty, "A has no inline image on the colliding message; B's must not be returned for A")
        XCTAssertEqual(b["cid1"]?.filePath, "/tmp/b.png")
    }

    func testDraftIsReadForItsAccount() async throws {
        let s = try await Self.fixture()
        // A draft under B naming the colliding message "M"; A's read of the same draft id must miss.
        try await s.upsertDraft(Draft(id: "d1", messageId: "M", accountId: Self.b))
        let a = try await s.draft(id: "d1", accountId: Self.a)
        let b = try await s.draft(id: "d1", accountId: Self.b)
        XCTAssertNil(a, "A has no draft with this id; B's must not be returned for A")
        XCTAssertEqual(b?.messageId, "M")
    }

    func testStarredMessageIDsStayInTheirAccount() async throws {
        let s = try await Self.fixture()
        // STARRED is on B's "M" only (see the fixture doc comment above).
        let starredA = try await s.starredMessageIDs(inThread: "T", accountId: Self.a)
        XCTAssertTrue(starredA.isEmpty, "A's message is not starred; B's star must not count")
        let starredB = try await s.starredMessageIDs(inThread: "T", accountId: Self.b)
        XCTAssertEqual(starredB, ["M"])
    }

    // MARK: - Task 7: search results carry their account

    /// `messageSummaries(ids:accounts:)` matches a bare id against every account IN `accounts`, so a
    /// search hit for B's message "M" would also surface A's colliding "M" whenever A was in scope too.
    /// `messageSummaries(refs:accounts:)` matches the PAIR instead, so a ref naming B's "M" can never
    /// resolve to A's.
    func testMessageSummariesForRefsMatchOnlyTheirOwnAccount() async throws {
        let s = try await Self.fixture()
        let rows = try await s.messageSummaries(refs: [MessageRef(accountId: Self.b, id: "M")],
                                                accounts: [Self.a, Self.b])
        XCTAssertEqual(rows.map(\.accountId), [Self.b], "a ref for B must not also surface A's colliding message")
        XCTAssertEqual(rows.first?.subject, "B mail")
    }

    /// `accounts` is kept as defense-in-depth even once the ref is exact: a ref whose account is not in
    /// `accounts` is skipped rather than trusted outright, in case a seam ever hands back a hit for an
    /// account nobody asked about.
    func testMessageSummariesForRefsSkipARefOutsideAccounts() async throws {
        let s = try await Self.fixture()
        let rows = try await s.messageSummaries(refs: [MessageRef(accountId: Self.b, id: "M")], accounts: [Self.a])
        XCTAssertTrue(rows.isEmpty, "a ref for an account outside the scope must be skipped")
    }

    /// The same fix, for conversation mode: `threadSummaries(ids:accounts:)` matches a bare thread id
    /// against every account IN `accounts`, so a search that collapsed to B's thread "T" would also
    /// surface A's colliding "T". `threadSummaries(refs:accounts:)` matches the PAIR instead.
    func testThreadSummariesForRefsMatchOnlyTheirOwnAccount() async throws {
        let s = try await Self.fixture()
        let rows = try await s.threadSummaries(refs: [MessageRef(accountId: Self.b, id: "T")],
                                               accounts: [Self.a, Self.b])
        XCTAssertEqual(rows.map(\.accountId), [Self.b], "a ref for B must not also surface A's colliding thread")
        XCTAssertEqual(rows.first?.subject, "B mail")
    }
}

extension CollidingIdentityTests {
    /// One compose window per draft finds the draft by the message the list shows, in its own account.
    func testADraftIsFoundByItsMessageInItsOwnAccount() async throws {
        let s = try await Self.fixture()
        try await s.upsertDraft(Draft(id: "draft-a", messageId: "M", threadId: "T", accountId: Self.a))
        try await s.upsertDraft(Draft(id: "draft-b", messageId: "M", threadId: "T", accountId: Self.b))
        let a = try await s.draft(forMessage: "M", accountId: Self.a)
        let b = try await s.draft(forMessage: "M", accountId: Self.b)
        let none = try await s.draft(forMessage: "other", accountId: Self.a)
        XCTAssertEqual(a?.id, "draft-a")
        XCTAssertEqual(b?.id, "draft-b")
        XCTAssertNil(none)
    }
}

import XCTest
import GRDB
@testable import MailStore

/// Differential test: the SQL thread-aggregation path (`summariesViaSQL`, production) must produce
/// byte-identical `ThreadSummary` output to the Swift oracle (`summariesViaSwift`, = the old
/// fetch-all + summarize) for every selection. This is the correctness gate for the GRE-182
/// optimization — it turns "identical to the previous behavior" into a machine-checked invariant.
/// The fixture deliberately exercises every field that is tricky to reproduce in SQL.
///
/// Blind spot (by construction): the fixtures use ASCII senders, so they do NOT cover the one known,
/// accepted divergence — a sender appearing in two Unicode normalizations (NFC vs NFD) within a thread
/// dedups to one participant in the oracle (Swift canonical equivalence) but two in the SQL path (BINARY
/// collation). Documented in summariesViaSQL / robustness-followups-findings.md; cosmetic, not fixed here.
final class SummariesParityTests: XCTestCase {
    private func d(_ t: Double) -> Date { Date(timeIntervalSince1970: t) }

    private func seededStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "UNREAD", name: "Unread", type: "system"),
            Label(id: "STARRED", name: "Starred", type: "system"),
            Label(id: "SENT", name: "Sent", type: "system"),
            Label(id: "TRASH", name: "Trash", type: "system"),
            Label(id: "SPAM", name: "Spam", type: "system"),
            Label(id: "CATEGORY_SOCIAL", name: "Social", type: "system"),
            Label(id: "DRAFT", name: "Drafts", type: "system"),
        ])
        try await s.upsertThreads([Thread(id: "T1"), Thread(id: "T2"), Thread(id: "T3"),
                                   Thread(id: "T4"), Thread(id: "T5"), Thread(id: "T6")])
        try await s.upsertMessages([
            // T1: distinct dates, distinct senders (participant order alice,bob,carol), 1 unread.
            Message(id: "m1a", threadId: "T1", sender: "alice@x.com", subject: "T1 oldest", snippet: "s-old", internalDate: d(100)),
            Message(id: "m1b", threadId: "T1", sender: "bob@x.com",   subject: "T1 mid",    snippet: "s-mid", internalDate: d(200)),
            Message(id: "m1c", threadId: "T1", sender: "carol@x.com", subject: "T1 newest", snippet: "s-new", internalDate: d(300)),
            // T2: TIE on internalDate (m2a & m2b same date -> id breaks it); duplicate sender dave.
            // It also holds TWO drafts, which is the case that separates a draft COUNT from a flag.
            Message(id: "m2b", threadId: "T2", sender: "dave@x.com",  subject: "T2 b", snippet: "s2b", internalDate: d(500)),
            Message(id: "m2a", threadId: "T2", sender: "dave@x.com",  subject: "T2 a", snippet: "s2a", internalDate: d(500)),
            Message(id: "m2c", threadId: "T2", sender: "erin@x.com",  subject: "T2 c", snippet: "s2c", internalDate: d(600)),
            // T3: all-nil dates; a nil sender in the middle; duplicate sender frank.
            Message(id: "m3a", threadId: "T3", sender: "frank@x.com", subject: "T3 a", snippet: "s3a", internalDate: nil),
            Message(id: "m3b", threadId: "T3", sender: nil,           subject: "T3 b", snippet: "s3b", internalDate: nil),
            Message(id: "m3c", threadId: "T3", sender: "frank@x.com", subject: "T3 c", snippet: "s3c", internalDate: nil),
            // T4: single message, no unread.
            Message(id: "m4", threadId: "T4", sender: "gwen@x.com", subject: "T4", snippet: "s4", internalDate: d(150)),
            // T5: equal latestDate with T4 (cross-thread tie -> id breaks it); all unread.
            Message(id: "m5", threadId: "T5", sender: "hank@x.com", subject: "T5", snippet: "s5", internalDate: d(150)),
            // T6: nil (oldest) + dated, multi-label, so labelIds sort across messages is exercised.
            Message(id: "m6a", threadId: "T6", sender: "iris@x.com", subject: "T6 niloldest", snippet: "s6a", internalDate: nil),
            Message(id: "m6b", threadId: "T6", sender: "jack@x.com", subject: "T6 dated",     snippet: "s6b", internalDate: d(50)),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "m1a", labelId: "INBOX"), MessageLabel(messageId: "m1a", labelId: "UNREAD"),
            MessageLabel(messageId: "m1b", labelId: "INBOX"),
            MessageLabel(messageId: "m1c", labelId: "INBOX"), MessageLabel(messageId: "m1c", labelId: "STARRED"),
            MessageLabel(messageId: "m2a", labelId: "INBOX"), MessageLabel(messageId: "m2a", labelId: "UNREAD"),
            MessageLabel(messageId: "m2a", labelId: "DRAFT"),
            MessageLabel(messageId: "m2b", labelId: "INBOX"), MessageLabel(messageId: "m2b", labelId: "CATEGORY_SOCIAL"),
            MessageLabel(messageId: "m2b", labelId: "DRAFT"),
            MessageLabel(messageId: "m2c", labelId: "INBOX"), MessageLabel(messageId: "m2c", labelId: "UNREAD"),
            MessageLabel(messageId: "m3a", labelId: "STARRED"),
            MessageLabel(messageId: "m3b", labelId: "SENT"),
            // m3c: no labels
            MessageLabel(messageId: "m4", labelId: "INBOX"), MessageLabel(messageId: "m4", labelId: "DRAFT"),
            MessageLabel(messageId: "m5", labelId: "INBOX"), MessageLabel(messageId: "m5", labelId: "UNREAD"),
            // A trashed draft: Gmail keeps both labels on one, and it must NOT count (GRE-475).
            MessageLabel(messageId: "m6a", labelId: "TRASH"), MessageLabel(messageId: "m6a", labelId: "DRAFT"),
            MessageLabel(messageId: "m6b", labelId: "TRASH"), MessageLabel(messageId: "m6b", labelId: "STARRED"),
        ])
        return s
    }

    private func assertParity(_ s: MailStore, _ sql: String, _ args: StatementArguments, _ label: String,
                              showingTrash: Bool = false,
                              file: StaticString = #filePath, line: UInt = #line) async throws {
        let viaSQL = try await s.summariesViaSQL(threadIDsSQL: sql, arguments: args,
                                                 accounts: [Account.migratedID], showingTrash: showingTrash)
        let viaSwift = try await s.summariesViaSwift(threadIDsSQL: sql, arguments: args,
                                                     showingTrash: showingTrash)
        XCTAssertEqual(viaSQL, viaSwift, "parity mismatch for \(label)", file: file, line: line)
    }

    // Selections yield `(accountId, threadId)` pairs, the contract `summariesViaSQL` matches on.
    private let labelSel = "SELECT DISTINCT message.accountId AS accountId, message.threadId AS threadId FROM message JOIN message_label ON message_label.messageId = message.id AND message_label.accountId = message.accountId WHERE message_label.labelId = ?"
    private let allMailSel = "SELECT DISTINCT message.accountId AS accountId, message.threadId AS threadId FROM message WHERE NOT EXISTS (SELECT 1 FROM message_label WHERE message_label.messageId = message.id AND message_label.accountId = message.accountId AND message_label.labelId IN ('TRASH','SPAM'))"

    func testParityInboxLabel() async throws {
        try await assertParity(seededStore(), labelSel, ["INBOX"], "INBOX")
    }
    func testParityStarredLabel() async throws {
        // T1 (m1c), T3 (m3a), T6 (m6b) — exercises archived + all-nil-date + multi-label threads.
        try await assertParity(seededStore(), labelSel, ["STARRED"], "STARRED")
    }
    func testParityAllMail() async throws {
        try await assertParity(seededStore(), allMailSel, [], "AllMail")
    }
    func testParityAllThreads() async throws {
        try await assertParity(seededStore(), "SELECT DISTINCT accountId, threadId FROM message", [], "AllThreads")
    }
    /// The Trash mailbox INVERTS the rule, so parity has to be checked in that direction too or the
    /// oracle only ever proves the common case (GRE-484).
    func testParityTrashMailbox() async throws {
        try await assertParity(seededStore(), labelSel, ["TRASH"], "TRASH", showingTrash: true)
    }

    func testParityEmptySelection() async throws {
        try await assertParity(seededStore(), "SELECT DISTINCT accountId, threadId FROM message WHERE 1=0", [], "Empty")
    }

    /// Covers the wiring too: the PUBLIC method (which now routes through summariesViaSQL) equals the oracle.
    func testPublicInboxMatchesOracle() async throws {
        let s = try await seededStore()
        let pub = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        let oracle = try await s.summariesViaSwift(threadIDsSQL: labelSel, arguments: ["INBOX"])
        XCTAssertEqual(pub, oracle)
    }

    /// Broader coverage than the hand-crafted fixture: a larger DETERMINISTIC generated mailbox
    /// (no RNG, reproducible) whose index arithmetic manufactures nils, within-thread date ties,
    /// duplicate + nil senders, and varied label sets — then asserts parity across many selections.
    func testParityGeneratedVaried() async throws {
        let s = try MailStore()
        // DRAFT is in the pool so generated threads land on 0, 1 and 2+ drafts, which is what makes the
        // SQL draft COUNT differentially compared against the oracle rather than merely present.
        let labelPool = ["INBOX", "UNREAD", "STARRED", "SENT", "TRASH", "SPAM", "CATEGORY_SOCIAL",
                         "CATEGORY_PROMOTIONS", "DRAFT"]
        try await s.upsertLabels(labelPool.map { Label(id: $0, name: $0, type: "system") })
        let threadCount = 14
        try await s.upsertThreads((0..<threadCount).map { Thread(id: "TT\($0)") })

        let senders: [String?] = ["a@x.com", "b@x.com", "c@x.com", nil, "a@x.com"]   // includes nil + duplicate
        var msgs: [Message] = []
        var mls: [MessageLabel] = []
        var seenML = Set<String>()   // dedup (messageId,labelId) — the PK
        func addLabel(_ mid: String, _ lbl: String) {
            if seenML.insert("\(mid)|\(lbl)").inserted { mls.append(MessageLabel(messageId: mid, labelId: lbl)) }
        }
        var mid = 0
        for t in 0..<threadCount {
            let n = 1 + (t % 4)   // 1..4 messages per thread
            for k in 0..<n {
                let id = String(format: "gm%03d", mid); mid += 1
                let date: Date?
                switch (t + k) % 4 {
                case 0:  date = nil                                                // some nil
                case 1:  date = Date(timeIntervalSince1970: Double(1000 + t * 10)) // ties within a thread (k-independent)
                default: date = Date(timeIntervalSince1970: Double(1000 + t * 10 + k))
                }
                // Deterministic attachment flag so the SQL MAX(hasAttachments) OVER (PARTITION BY
                // threadId) is differentially compared against the oracle's .contains: (t+k)%3==0 yields
                // all-false threads, all-true single-message threads, AND within-thread mixes (a false
                // msg0 with a true msg1), which is the case that actually exercises the MAX aggregation.
                let hasAttachments = (t + k) % 3 == 0
                msgs.append(Message(id: id, threadId: "TT\(t)", sender: senders[(t + k) % senders.count],
                                    subject: "subj-\(id)", snippet: "snip-\(id)", internalDate: date,
                                    hasAttachments: hasAttachments))
                addLabel(id, labelPool[(t + k) % labelPool.count])
                if (t * 3 + k) % 3 == 0 { addLabel(id, "UNREAD") }
                if k == 0 { addLabel(id, "INBOX") }   // guarantee some inbox threads
            }
        }
        try await s.upsertMessages(msgs)
        try await s.upsertMessageLabels(mls)

        for lbl in labelPool {
            try await assertParity(s, labelSel, [lbl], "gen:\(lbl)")
        }
        try await assertParity(s, allMailSel, [], "gen:allmail")
        try await assertParity(s, "SELECT DISTINCT accountId, threadId FROM message", [], "gen:all")
    }

    /// The parity tests compare the two implementations against each other, which would pass if both
    /// were wrong in the same way. This pins the SQL path's draft count to absolute numbers: T2 holds
    /// two drafts, T4 one, T1 none (GRE-475).
    func testDraftCountsAreCountedPerMessage() async throws {
        let s = try await seededStore()
        let byID = Dictionary(uniqueKeysWithValues:
            try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID]).map { ($0.id, $0.draftCount) })
        XCTAssertEqual(byID["T2"], 2)
        XCTAssertEqual(byID["T4"], 1)
        XCTAssertEqual(byID["T1"], 0)
    }

    /// GRE-484, the founder's own flow: create a draft in a thread, delete it, and the row's count
    /// kept the deleted message. T6 has two messages, both TRASH, one of them also DRAFT — so outside
    /// the Trash it contributes NOTHING, and inside the Trash it is the whole conversation.
    func testAThreadRowDescribesOnlyTheMessagesItsConversationWillShow() async throws {
        let s = try await seededStore()
        // T2: three messages in the Inbox, none trashed.
        let inbox = Dictionary(uniqueKeysWithValues:
            try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID]).map { ($0.id, $0) })
        XCTAssertEqual(inbox["T2"]?.messageCount, 3)
        // T1 has three untrashed messages and three distinct senders.
        XCTAssertEqual(inbox["T1"]?.participants.count, 3)

        let trash = Dictionary(uniqueKeysWithValues:
            try await s.threadSummaries(inLabel: "TRASH", accounts: [Account.migratedID]).map { ($0.id, $0) })
        // Inverted: in the Trash the count is the TRASHED messages, which is what that conversation
        // shows, and the trashed draft now does carry its marker.
        XCTAssertEqual(trash["T6"]?.messageCount, 2)
        XCTAssertEqual(trash["T6"]?.draftCount, 1)
    }

    /// The symptom the founder hit, isolated: a thread whose newest message is trashed must not take
    /// its snippet or its date from that message outside the Trash.
    func testSnippetAndDateComeFromAMessageTheConversationShows() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "I", type: "system"),
                                  Label(id: "TRASH", name: "T", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([
            Message(id: "keep", threadId: "t1", sender: "a@x.com", subject: "S", snippet: "visible",
                    internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "gone", threadId: "t1", sender: "b@x.com", subject: "S", snippet: "deleted",
                    internalDate: Date(timeIntervalSince1970: 200)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "keep", labelId: "INBOX"),
                                         MessageLabel(messageId: "gone", labelId: "INBOX"),
                                         MessageLabel(messageId: "gone", labelId: "TRASH")])

        let rows = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.snippet, "visible", "the row previewed a message the conversation hides")
        XCTAssertEqual(row.latestDate, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(row.messageCount, 1)
        XCTAssertEqual(row.participants, ["a@x.com"], "a sender with only a trashed message was named")
    }

    /// A draft that has been thrown away must not put a Draft marker on the row. Gmail keeps BOTH
    /// labels on a trashed draft, and the conversation view hides trashed messages outside the Trash
    /// mailbox, so counting one would make the list claim a draft the pane does not show. T6's m6a
    /// carries DRAFT and TRASH together.
    func testATrashedDraftDoesNotCount() async throws {
        let s = try await seededStore()
        let all = try await s.summariesViaSQL(threadIDsSQL: "SELECT DISTINCT accountId, threadId FROM message",
                                              arguments: [], accounts: [Account.migratedID])
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0.draftCount) })
        // T6's messages are ALL trashed, so outside the Trash it has nothing to describe and yields
        // no row at all. No mailbox list selects it there: `trashExclusion` needs an untrashed
        // message, and All Mail excludes TRASH outright.
        XCTAssertNil(byID["T6"])
        XCTAssertEqual(byID["T2"], 2, "untrashed drafts still count")
    }

    /// Search obeys the same rule as every other list (founder-reported, 2026-09-22). It was exempt
    /// for about an hour, and in that time a search row read "4" over a conversation whose pane showed
    /// one message: the other three were trashed drafts. A row must never promise more than the
    /// conversation behind it will show, whichever list it is in.
    func testSearchRowsDescribeOnlyWhatTheConversationWillShow() async throws {
        let s = try await seededStore()
        // `refs:`, not the deleted ids-based `threadSummaries(ids:accounts:)` (GRE-205 Task 8: it had
        // no production caller once search moved onto `MessageRef` pairs).
        // T2 has three messages, none trashed, so search sees all three.
        let t2 = try await s.threadSummaries(refs: [MessageRef(accountId: Account.migratedID, id: "T2")],
                                             accounts: [Account.migratedID])
        XCTAssertEqual(t2.first?.messageCount, 3)
        // T6's messages are ALL trashed, so there is nothing for a search row to describe and it is
        // not listed. Gmail's own search excludes Trash by default, so this matches it.
        let t6 = try await s.threadSummaries(refs: [MessageRef(accountId: Account.migratedID, id: "T6")],
                                             accounts: [Account.migratedID])
        XCTAssertTrue(t6.isEmpty)
    }
}

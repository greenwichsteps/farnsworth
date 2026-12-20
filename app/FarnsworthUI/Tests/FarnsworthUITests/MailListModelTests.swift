import XCTest
@testable import FarnsworthUI
import MailStore

@MainActor
final class MailListModelTests: XCTestCase {
    private func seededStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "Jane Doe <jane@example.com>",
                    subject: "Hello", snippet: "hi there",
                    internalDate: Date(timeIntervalSince1970: 1_000_000)),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "m1", labelId: "INBOX"),
            MessageLabel(messageId: "m1", labelId: "UNREAD"),
        ])
        return s
    }

    /// Responsiveness pass, 2026-12-04: leaving Important for All Mail held the main thread 670 ms,
    /// inside one `NSTableView endUpdates` removing 300 rows and inserting 300. The view keys the List on
    /// `listIdentity`, so rows from ANOTHER list get a fresh table (views for the visible rows only),
    /// while a reload of the same list (a sync) still updates in place, keeping scroll and selection.
    func testTheListIdentityChangesOnlyWhenTheRowsComeFromAnotherList() async throws {
        let s = try await seededStore()
        let model = MailListModel(store: s)
        let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")
        let me: Set<String> = [Account.migratedID]
        await model.load(inbox, accounts: me)
        let inboxIdentity = model.listIdentity
        await model.load(inbox, accounts: me)
        XCTAssertEqual(model.listIdentity, inboxIdentity, "a reload of the same list keeps the table")
        await model.load(.allMail, accounts: me)
        let allMailIdentity = model.listIdentity
        XCTAssertNotEqual(allMailIdentity, inboxIdentity, "another mailbox gets a fresh table")
        await model.load(inbox, accounts: me)
        XCTAssertNotEqual(model.listIdentity, allMailIdentity, "and so does going back")
    }

    /// Responsiveness follow-up, 2026-12-04: a mailbox's first visit in a run read its pages off disk
    /// (Sent 155 to 666 ms, then 57). Launch warms the big ones in the background; warming must read
    /// without touching what is on screen.
    func testWarmingReadsWithoutChangingTheRowsOnScreen() async throws {
        let s = try await seededStore()
        let model = MailListModel(store: s)
        let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")
        await model.load(inbox, accounts: [Account.migratedID])
        let rows = model.rows.map(\.id), identity = model.listIdentity
        let read = await model.warm([.allMail, .systemLabel(id: "SENT", name: "Sent")], accounts: [Account.migratedID])
        XCTAssertEqual(read, 2, "both mailboxes read")
        XCTAssertEqual(model.rows.map(\.id), rows)
        XCTAssertEqual(model.listIdentity, identity)
    }

    func testMapsSummaryToRowWithParsedSenderAndFormattedDate() async throws {
        let s = try await seededStore()
        let model = MailListModel(store: s)
        let now = Date(timeIntervalSince1970: 1_000_000 + 3600)   // same day, +1h
        await model.load(.systemLabel(id: "INBOX", name: "Inbox"), accounts: [Account.migratedID], now: now)

        XCTAssertEqual(model.rows.count, 1)
        let row = try XCTUnwrap(model.rows.first)
        XCTAssertEqual(row.id, .thread("t1"))
        XCTAssertEqual(row.participants.map(\.name), ["Jane Doe"])
        XCTAssertEqual(row.subject, "Hello")
        XCTAssertEqual(row.snippet, "hi there")
        XCTAssertTrue(row.isUnread)
        XCTAssertEqual(row.messageCount, 1)
    }

    func testRowDecodesHTMLEntitiesInTheSnippet() async throws {
        // Gmail's snippet is HTML-escaped; the list showed `Let&#39;s go` (ruling R17: decode at display).
        let s = try await seededStore()
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "Jane Doe <jane@example.com>",
                    subject: "Hello", snippet: "Let&#39;s go",
                    internalDate: Date(timeIntervalSince1970: 1_000_000)),
        ])
        let model = MailListModel(store: s)
        await model.load(.systemLabel(id: "INBOX", name: "Inbox"), accounts: [Account.migratedID], now: Date())

        XCTAssertEqual(try XCTUnwrap(model.rows.first).snippet, "Let's go")
    }

    func testRowFlagsSpamMembership() async throws {
        // The toolbar's ⇧⌘J needs to know whether the open thread is already in Spam, so it can offer
        // "Not spam" there instead of re-reporting spam (which is a no-op). Mirrors `isInInbox`.
        let s = try await seededStore()
        try await s.upsertLabels([Label(id: "SPAM", name: "SPAM", type: "system")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "SPAM")])
        let model = MailListModel(store: s)
        await model.load(.systemLabel(id: "SPAM", name: "Spam"), accounts: [Account.migratedID], now: Date())

        XCTAssertTrue(try XCTUnwrap(model.rows.first).isInSpam)
    }

    func testRowNotFlaggedSpamWhenOnlyInInbox() async throws {
        let s = try await seededStore()
        let model = MailListModel(store: s)
        await model.load(.systemLabel(id: "INBOX", name: "Inbox"), accounts: [Account.migratedID], now: Date())

        XCTAssertFalse(try XCTUnwrap(model.rows.first).isInSpam)
    }

    func testEmptyMailboxYieldsNoRows() async throws {
        let s = try await seededStore()
        let model = MailListModel(store: s)
        await model.load(.systemLabel(id: "TRASH", name: "Trash"), accounts: [Account.migratedID], now: Date())
        XCTAssertTrue(model.rows.isEmpty)
    }

    func testMissingSubjectFallsBack() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t9")])
        try await s.upsertMessages([Message(id: "m9", threadId: "t9", sender: "a@b.com",
                                            subject: nil, snippet: "s",
                                            internalDate: Date(timeIntervalSince1970: 5))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m9", labelId: "INBOX")])
        let model = MailListModel(store: s)
        await model.load(.systemLabel(id: "INBOX", name: "Inbox"), accounts: [Account.migratedID], now: Date())
        XCTAssertEqual(model.rows.first?.subject, "(no subject)")
    }

    func testAllMailLoadsThreadsOutsideTrashSpam() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "TRASH", name: "TRASH", type: "system")])
        try await s.upsertThreads([Thread(id: "tA"), Thread(id: "tI"), Thread(id: "tT")])
        try await s.upsertMessages([
            Message(id: "mA", threadId: "tA", sender: "a@x.com", subject: "Arch", snippet: "s",
                    internalDate: Date(timeIntervalSince1970: 300)),
            Message(id: "mI", threadId: "tI", sender: "b@x.com", subject: "Inb", snippet: "s",
                    internalDate: Date(timeIntervalSince1970: 200)),
            Message(id: "mT", threadId: "tT", sender: "c@x.com", subject: "Trash", snippet: "s",
                    internalDate: Date(timeIntervalSince1970: 100)),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "mI", labelId: "INBOX"),
            MessageLabel(messageId: "mT", labelId: "TRASH"),
            // mA archived, no labels: reachable only via All Mail
        ])
        let model = MailListModel(store: s)
        await model.load(.allMail, accounts: [Account.migratedID], now: Date())
        XCTAssertEqual(model.rows.map(\.id), [.thread("tA"), .thread("tI")])   // archived + inbox, trash excluded, latest first
    }

    func testStarredMappedFromLabels() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m1", labelId: "STARRED")])
        let model = MailListModel(store: s)
        await model.load(.systemLabel(id: "INBOX", name: "Inbox"), accounts: [Account.migratedID], now: Date())
        XCTAssertTrue(try XCTUnwrap(model.rows.first).isStarred)
    }

    func testMessageModeListsEachMessageWithItsOwnFlagsAndChips() async throws {
        // Fails if message mode builds rows from thread summaries: one row, with m2's star and label
        // lighting m1 as well.
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system"),
                                  Label(id: "L1", name: "Mercury", type: "user")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "Jane Doe <jane@example.com>", subject: "Hello",
                    snippet: "Let&#39;s go", internalDate: Date(timeIntervalSince1970: 1_000_000)),
            Message(id: "m2", threadId: "t1", sender: "Bob <bob@example.com>", subject: "Re: Hello",
                    snippet: "sure", internalDate: Date(timeIntervalSince1970: 1_000_100), hasAttachments: true),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "m1", labelId: "INBOX"), MessageLabel(messageId: "m1", labelId: "UNREAD"),
            MessageLabel(messageId: "m2", labelId: "INBOX"), MessageLabel(messageId: "m2", labelId: "STARRED"),
            MessageLabel(messageId: "m2", labelId: "L1"),
        ])
        let model = MailListModel(store: s)
        model.mode = .messages

        await model.load(.systemLabel(id: "INBOX", name: "Inbox"), accounts: [Account.migratedID], now: Date(timeIntervalSince1970: 1_000_200))

        XCTAssertEqual(model.rows.map(\.id), [.message("m2"), .message("m1")])
        let m2 = try XCTUnwrap(model.rows.first)
        let m1 = try XCTUnwrap(model.rows.last)
        XCTAssertEqual(m2.threadID, "t1")
        XCTAssertEqual(m1.threadID, "t1")
        XCTAssertEqual(m2.participants.map(\.name), ["Bob"], "a message row lists its own sender and nobody else")
        XCTAssertEqual(m2.subject, "Re: Hello")
        XCTAssertTrue(m2.isStarred)
        XCTAssertFalse(m2.isUnread)
        XCTAssertTrue(m2.hasAttachments)
        XCTAssertEqual(m2.chips, [RowChip(name: "Mercury", isSystem: false)], "Inbox is suppressed in the Inbox")
        XCTAssertFalse(m1.isStarred, "the sibling's star is not this message's")
        XCTAssertTrue(m1.isUnread)
        XCTAssertFalse(m1.hasAttachments)
        XCTAssertEqual(m1.snippet, "Let's go")
        XCTAssertEqual(m1.chips, [])
        XCTAssertEqual(m1.messageCount, 1)
        XCTAssertEqual(m2.messageCount, 1)
    }

    /// GRE-475 end to end: the row carries everyone who wrote, oldest first, with their addresses, and
    /// a draft COUNT rather than a flag. The old row took `participants.first` and threw the rest away.
    func testAThreadRowCarriesEveryParticipantAndOneEntryPerDraft() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "DRAFT", name: "DRAFT", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "Morgan <morgan@x.com>", subject: "Hello",
                    snippet: "a", internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "m2", threadId: "t1", sender: "Lee Wang <lee@greystoneco.example>",
                    subject: "Re: Hello", snippet: "b", internalDate: Date(timeIntervalSince1970: 200)),
            Message(id: "m3", threadId: "t1", sender: "Riley <riley@x.com>", subject: "Re: Hello",
                    snippet: "c", internalDate: Date(timeIntervalSince1970: 300)),
            // Two unsent replies, which is the case a DRAFT label alone cannot express.
            Message(id: "m4", threadId: "t1", sender: "Lee Wang <lee@greystoneco.example>",
                    subject: "Re: Hello", snippet: "d", internalDate: Date(timeIntervalSince1970: 400)),
            Message(id: "m5", threadId: "t1", sender: "Lee Wang <lee@greystoneco.example>",
                    subject: "Re: Hello", snippet: "e", internalDate: Date(timeIntervalSince1970: 500)),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "m1", labelId: "INBOX"),
            MessageLabel(messageId: "m4", labelId: "DRAFT"),
            MessageLabel(messageId: "m5", labelId: "DRAFT"),
        ])
        let model = MailListModel(store: s)
        await model.load(.systemLabel(id: "INBOX", name: "Inbox"), accounts: [Account.migratedID],
                         now: Date(timeIntervalSince1970: 600))

        let row = try XCTUnwrap(model.rows.first)
        XCTAssertEqual(row.participants.map(\.name), ["Morgan", "Lee Wang", "Riley"])
        XCTAssertEqual(row.participants.map(\.address),
                       ["morgan@x.com", "lee@greystoneco.example", "riley@x.com"],
                       "addresses are carried, or the row could never say which participant is you")
        XCTAssertEqual(row.draftCount, 2)

        // What the column renders, with the user's own address folded to "me": Gmail's form.
        let names = ParticipantList.names(row.participants, selfAddress: "lee@greystoneco.example")
        XCTAssertEqual(names, ["Morgan", "me", "Riley"])
        XCTAssertEqual(ParticipantList.ladder(names: names, draftCount: row.draftCount).first,
                       [.name("Morgan"), .name("me"), .name("Riley"), .draft, .draft])
    }
}

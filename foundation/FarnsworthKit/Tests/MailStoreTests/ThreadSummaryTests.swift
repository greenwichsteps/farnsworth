import XCTest
import Foundation
@testable import MailStore

final class ThreadSummaryTests: XCTestCase {
    func testSummarizePure() {
        let msgs = [
            Message(id: "M1", threadId: "T1", sender: "a@x.com", snippet: "first",
                    internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "M2", threadId: "T1", sender: "b@x.com", snippet: "latest",
                    internalDate: Date(timeIntervalSince1970: 200)),
        ]
        let labels = [
            MessageLabel(messageId: "M1", labelId: "INBOX"),
            MessageLabel(messageId: "M2", labelId: "INBOX"),
            MessageLabel(messageId: "M2", labelId: "UNREAD"),
        ]
        let s = MailStore.summarize(messages: msgs, labels: labels)
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s[0].id, "T1")
        XCTAssertEqual(s[0].snippet, "latest")
        XCTAssertEqual(s[0].participants, ["a@x.com", "b@x.com"])
        XCTAssertEqual(s[0].unreadCount, 1)
        XCTAssertEqual(Set(s[0].labelIds), ["INBOX", "UNREAD"])
    }

    func testThreadSummariesInLabel() async throws {
        let store = try MailStore()
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await store.upsertThreads([Thread(id: "T1"), Thread(id: "T2")])
        try await store.upsertMessages([
            Message(id: "M1", threadId: "T1", internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "M2", threadId: "T2", internalDate: Date(timeIntervalSince1970: 300)),
        ])
        try await store.upsertMessageLabels([
            MessageLabel(messageId: "M1", labelId: "INBOX"),
            MessageLabel(messageId: "M2", labelId: "INBOX"),
        ])
        let summaries = try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertEqual(summaries.map(\.id), ["T2", "T1"])
    }

    func testThreadSummariesAllMail() async throws {
        // All Mail = every thread except those only in Trash/Spam (Gmail semantics),
        // ordered by latest message date descending.
        let store = try MailStore()
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "TRASH", name: "Trash", type: "system"),
            Label(id: "SPAM", name: "Spam", type: "system"),
        ])
        try await store.upsertThreads([
            Thread(id: "TArch"), Thread(id: "TInbox"), Thread(id: "TTrash"), Thread(id: "TSpam"),
        ])
        try await store.upsertMessages([
            Message(id: "MArch", threadId: "TArch", internalDate: Date(timeIntervalSince1970: 400)),
            Message(id: "MInbox", threadId: "TInbox", internalDate: Date(timeIntervalSince1970: 300)),
            Message(id: "MTrash", threadId: "TTrash", internalDate: Date(timeIntervalSince1970: 200)),
            Message(id: "MSpam", threadId: "TSpam", internalDate: Date(timeIntervalSince1970: 100)),
        ])
        try await store.upsertMessageLabels([
            MessageLabel(messageId: "MInbox", labelId: "INBOX"),
            MessageLabel(messageId: "MTrash", labelId: "TRASH"),
            MessageLabel(messageId: "MSpam", labelId: "SPAM"),
            // MArch has no labels: archived, reachable only via All Mail.
        ])
        let summaries = try await store.threadSummariesAllMail(accounts: [Account.migratedID])
        XCTAssertEqual(summaries.map(\.id), ["TArch", "TInbox"])
    }

    func testUnreadThreadCounts() async throws {
        // Per label, the number of distinct threads that have at least one unread message.
        let store = try MailStore()
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "UNREAD", name: "Unread", type: "system"),
            Label(id: "IMPORTANT", name: "Important", type: "system"),
        ])
        try await store.upsertThreads([Thread(id: "t1"), Thread(id: "t2"), Thread(id: "t3")])
        try await store.upsertMessages([
            Message(id: "m1", threadId: "t1", internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "m2", threadId: "t2", internalDate: Date(timeIntervalSince1970: 200)),
            Message(id: "m3", threadId: "t3", internalDate: Date(timeIntervalSince1970: 300)),
        ])
        try await store.upsertMessageLabels([
            MessageLabel(messageId: "m1", labelId: "INBOX"),
            MessageLabel(messageId: "m1", labelId: "UNREAD"),   // t1: unread in inbox
            MessageLabel(messageId: "m2", labelId: "INBOX"),     // t2: read in inbox
            MessageLabel(messageId: "m3", labelId: "IMPORTANT"),
            MessageLabel(messageId: "m3", labelId: "UNREAD"),    // t3: unread important
        ])
        let counts = try await store.unreadThreadCounts(accounts: [Account.migratedID])
        XCTAssertEqual(counts["INBOX"], 1)       // t1 unread; t2 read
        XCTAssertEqual(counts["IMPORTANT"], 1)   // t3 unread
        XCTAssertNil(counts["UNREAD"])           // the UNREAD pseudo-label is not reported
    }

    func testSummaryHasAttachments() async throws {
        // A thread has an attachment if ANY of its messages does (drives the list paperclip).
        let store = try MailStore()
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await store.upsertThreads([Thread(id: "T1"), Thread(id: "T2")])
        try await store.upsertMessages([
            Message(id: "M1a", threadId: "T1", internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "M1b", threadId: "T1", internalDate: Date(timeIntervalSince1970: 150), hasAttachments: true),
            Message(id: "M2", threadId: "T2", internalDate: Date(timeIntervalSince1970: 300)),
        ])
        try await store.upsertMessageLabels([
            MessageLabel(messageId: "M1a", labelId: "INBOX"),
            MessageLabel(messageId: "M1b", labelId: "INBOX"),
            MessageLabel(messageId: "M2", labelId: "INBOX"),
        ])
        let byID = Dictionary(uniqueKeysWithValues: (try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])).map { ($0.id, $0) })
        XCTAssertEqual(byID["T1"]?.hasAttachments, true)    // one message carries an attachment
        XCTAssertEqual(byID["T2"]?.hasAttachments, false)
    }

    func testUnreadMessageIDsInThread() async throws {
        let store = try MailStore()
        try await store.upsertLabels([Label(id: "UNREAD", name: "Unread", type: "system")])
        try await store.upsertThreads([Thread(id: "T1"), Thread(id: "T2")])
        try await store.upsertMessages([
            Message(id: "m1", threadId: "T1", internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "T1", internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "m3", threadId: "T2", internalDate: Date(timeIntervalSince1970: 3)),
        ])
        try await store.upsertMessageLabels([
            MessageLabel(messageId: "m1", labelId: "UNREAD"),   // unread, in T1
            MessageLabel(messageId: "m3", labelId: "UNREAD"),   // unread, but in T2
        ])
        let ids = try await store.unreadMessageIDs(inThread: "T1")
        XCTAssertEqual(ids, ["m1"])   // m2 read; m3 is another thread
    }
}

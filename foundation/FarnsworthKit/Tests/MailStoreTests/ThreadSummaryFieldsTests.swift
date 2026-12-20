import XCTest
import Foundation
@testable import MailStore

final class ThreadSummaryFieldsTests: XCTestCase {
    private func msg(_ id: String, thread: String, subject: String?, date: TimeInterval) -> Message {
        Message(id: id, threadId: thread, sender: "a@b.com", subject: subject,
                snippet: "s", internalDate: Date(timeIntervalSince1970: date))
    }

    func testSubjectComesFromOldestMessageAndCountIsThreadSize() throws {
        let messages = [
            msg("m2", thread: "t1", subject: "Re: hello", date: 200),
            msg("m1", thread: "t1", subject: "hello", date: 100),
        ]
        let summaries = MailStore.summarize(messages: messages, labels: [])
        let t1 = try XCTUnwrap(summaries.first { $0.id == "t1" })
        XCTAssertEqual(t1.subject, "hello")
        XCTAssertEqual(t1.messageCount, 2)
    }

    func testSingleMessageThreadCountsOne() throws {
        let summaries = MailStore.summarize(messages: [msg("m1", thread: "t9", subject: "x", date: 1)], labels: [])
        XCTAssertEqual(summaries.first?.messageCount, 1)
    }

    /// GRE-475: the list draws one Draft marker per draft, so the summary counts drafts rather than
    /// reporting that DRAFT is somewhere in the thread. Two drafts in one thread is the case a flag
    /// cannot express, and a thread with none must not report one.
    func testDraftCountCountsMessagesNotThreads() throws {
        let messages = [
            msg("m1", thread: "t1", subject: "hello", date: 100),
            msg("m2", thread: "t1", subject: "Re: hello", date: 200),
            msg("m3", thread: "t1", subject: "Re: hello", date: 300),
            msg("m4", thread: "t2", subject: "other", date: 100),
        ]
        let labels = [MessageLabel(messageId: "m2", labelId: "DRAFT"),
                      MessageLabel(messageId: "m3", labelId: "DRAFT"),
                      MessageLabel(messageId: "m4", labelId: "DRAFT")]
        let summaries = MailStore.summarize(messages: messages, labels: labels)
        XCTAssertEqual(try XCTUnwrap(summaries.first { $0.id == "t1" }).draftCount, 2)
        // `summarize` is a PLAIN aggregator over the messages it is handed: trash visibility is a
        // selection concern applied before it (GRE-484), so m4's DRAFT counts here.
        XCTAssertEqual(try XCTUnwrap(summaries.first { $0.id == "t2" }).draftCount, 1)
    }
}

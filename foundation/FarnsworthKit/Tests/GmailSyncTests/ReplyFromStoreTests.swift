import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

/// Reply from stored headers (app/reply-headers-design.md): no Gmail call, and the same answer Gmail's
/// headers give.
final class ReplyFromStoreTests: XCTestCase {
    private let me: Set<String> = ["me@x.com"]

    /// One message, stored and served by the fake API with the same headers.
    private func both(_ id: String, from: String?, to: String?, cc: String? = nil, subject: String?,
                      messageId: String, references: String = "", replyTo: String = "",
                      account: String = Account.migratedID) async throws -> (FakeGmailAPI, MailStore) {
        let api = FakeGmailAPI(); let store = try MailStore()
        if account != Account.migratedID { try await store.upsertAccount(Account(id: account, email: "b@x", sortIndex: 1)) }
        try await store.upsertThreads([Thread(id: "T1", accountId: account)])
        try await store.upsertMessages([Message(id: id, threadId: "T1", sender: from, toRecipients: to, cc: cc,
                                                subject: subject, messageIdHeader: messageId,
                                                referencesHeader: references, replyToHeader: replyTo,
                                                accountId: account)])
        var headers: [GmailMessageMeta.Header] = []
        if let from { headers.append(.init(name: "From", value: from)) }
        if let to { headers.append(.init(name: "To", value: to)) }
        if let cc { headers.append(.init(name: "Cc", value: cc)) }
        if let subject { headers.append(.init(name: "Subject", value: subject)) }
        if !messageId.isEmpty { headers.append(.init(name: "Message-ID", value: messageId)) }
        if !references.isEmpty { headers.append(.init(name: "References", value: references)) }
        if !replyTo.isEmpty { headers.append(.init(name: "Reply-To", value: replyTo)) }
        api.messages = [GmailMessageMeta(id: id, threadId: "T1", payload: .init(headers: headers))]
        return (api, store)
    }

    /// The Gmail path's answer, with the store emptied so it must ask Gmail.
    private func fromGmail(_ api: FakeGmailAPI, _ id: String, all: Bool) async throws -> Composer.ReplyContext {
        try await Composer(api: api, store: try MailStore()).replyContext(toMessageID: id, all: all, selfAddresses: me)
    }

    func testAReplyFromStoredHeadersAsksGmailNothingAndMatchesGmail() async throws {
        let cases: [(String?, String?, String?, String?, String, String, String, Bool)] = [
            ("Boss <boss@x.com>", "me@x.com", nil, "Budget", "<p1@x>", "<root@x>", "", false),
            ("Boss <boss@x.com>", "me@x.com, c@x.com", "d@x.com", "Re: Budget", "<p1@x>", "", "", true),
            ("me@x.com", "a@x.com, b@x.com", nil, "Sent by me", "<p2@x>", "", "", false),   // reply to your own
            ("List <list@x.com>", "me@x.com", nil, "Digest", "<p3@x>", "", "reply@x.com", false),   // Reply-To
            ("a@x.com", "me@x.com", nil, nil, "<p4@x>", "", "", false),   // no Subject
        ]
        for (from, to, cc, subject, mid, refs, replyTo, all) in cases {
            let (api, store) = try await both("M", from: from, to: to, cc: cc, subject: subject,
                                              messageId: mid, references: refs, replyTo: replyTo)
            let local = try await Composer(api: api, store: store).replyContext(toMessageID: "M", all: all, selfAddresses: me)
            XCTAssertEqual(api.messageHeadersCalls, [], "a stored message asked Gmail")
            let gmail = try await fromGmail(api, "M", all: all)
            XCTAssertEqual(local, gmail, "stored and Gmail answers differ for \(from ?? "nil") / \(subject ?? "nil")")
        }
    }

    func testAMessageWithNoMessageIDHeaderRepliesWithoutInReplyTo() async throws {
        let (api, store) = try await both("M", from: "a@x.com", to: "me@x.com", subject: "S", messageId: "")
        let local = try await Composer(api: api, store: store).replyContext(toMessageID: "M", all: false, selfAddresses: me)
        XCTAssertEqual(api.messageHeadersCalls, [])
        XCTAssertNil(local.inReplyTo)
        let gmail = try await fromGmail(api, "M", all: false)
        XCTAssertEqual(local, gmail)
    }

    /// Review finding 1: a literal empty "Reply-To:" (or "Message-ID:") is absent, on BOTH paths.
    /// The Gmail path used to keep "" and address the reply to nobody.
    func testAnEmptyReplyToIsAbsentOnBothPaths() async throws {
        let (api, store) = try await both("M", from: "Boss <boss@x.com>", to: "me@x.com", subject: "S",
                                          messageId: "<m@x>", replyTo: "")
        api.messages = [GmailMessageMeta(id: "M", threadId: "T1", payload: .init(headers: [
            .init(name: "From", value: "Boss <boss@x.com>"), .init(name: "To", value: "me@x.com"),
            .init(name: "Subject", value: "S"), .init(name: "Message-ID", value: "<m@x>"),
            .init(name: "Reply-To", value: ""), .init(name: "References", value: "")]))]
        let local = try await Composer(api: api, store: store).replyContext(toMessageID: "M", all: false, selfAddresses: me)
        let gmail = try await fromGmail(api, "M", all: false)
        XCTAssertEqual(gmail.to, "Boss <boss@x.com>", "an empty Reply-To addressed the reply to nobody")
        XCTAssertEqual(gmail.references, ["<m@x>"])
        XCTAssertEqual(local, gmail)
    }

    func testMailSyncedBeforeHeadersWereKeptAsksGmail() async throws {
        let api = FakeGmailAPI(); let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M", threadId: "T1", sender: "a@x.com", subject: "S")])
        api.messages = [GmailMessageMeta(id: "M", threadId: "T1", payload: .init(headers: [
            .init(name: "From", value: "a@x.com"), .init(name: "Subject", value: "S"),
            .init(name: "Message-ID", value: "<m@x>")]))]
        let c = try await Composer(api: api, store: store).replyContext(toMessageID: "M", all: false, selfAddresses: me)
        XCTAssertEqual(api.messageHeadersCalls, ["M"])
        XCTAssertEqual(c.inReplyTo, "<m@x>")
    }

    func testTheStoredHeadersOfAnotherAccountAreNotUsed() async throws {
        let (api, store) = try await both("M", from: "a@x.com", to: "me@x.com", subject: "S",
                                          messageId: "<other@x>", account: "second")
        _ = try await Composer(api: api, store: store).replyContext(toMessageID: "M", all: false, selfAddresses: me)
        XCTAssertEqual(api.messageHeadersCalls, ["M"], "another account's stored row answered this account's reply")
    }
}

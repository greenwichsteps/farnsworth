import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

/// Naming the `.eml`, which is the part of forward-as-attachment with decisions in it.
final class ForwardedMessageFileTests: XCTestCase {
    private func name(_ subject: String) -> String { ForwardedMessageFile.filename(forSubject: subject) }

    func testItIsNamedAfterTheSubject() {
        XCTAssertEqual(name("Quarterly review"), "Quarterly review.eml")
    }

    /// The common case, not the edge one: a colon is a path separator to the Finder and "Re:" is in
    /// half the mail anyone forwards.
    func testAColonInTheSubjectDoesNotBecomeAPathSeparator() {
        XCTAssertEqual(name("Re: lunch"), "Re lunch.eml")
        XCTAssertEqual(name("a/b\\c"), "a b c.eml")
    }

    /// A bare ".eml" is a HIDDEN file on every Unix system, which is the one outcome that would make
    /// a successful attach look like nothing attached at all.
    func testAMessageWithNoSubjectStillGetsAVisibleName() {
        XCTAssertEqual(name(""), "Forwarded Message.eml")
        XCTAssertEqual(name("   "), "Forwarded Message.eml")
        XCTAssertEqual(name(":::"), "Forwarded Message.eml")
    }

    func testANewlineInAHeaderDoesNotSplitTheName() {
        XCTAssertEqual(name("two\nlines"), "two lines.eml")
    }

    /// Long enough to read, short enough to render in a client that shows attachment names.
    func testAVeryLongSubjectIsTrimmed() {
        let long = String(repeating: "a", count: 200)
        let result = name(long)
        XCTAssertTrue(result.hasSuffix(".eml"))
        XCTAssertLessThanOrEqual(result.count, ForwardedMessageFile.maxLength + 4)
    }

    /// `message/rfc822` is what makes a recipient's client offer to open it as a message rather than
    /// as an unknown blob.
    func testTheTypeIsTheOneForAnEmailInsideAnEmail() {
        XCTAssertEqual(ForwardedMessageFile.mimeType, "message/rfc822")
    }
}

/// The compose itself.
@MainActor
final class ForwardAsAttachmentTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing
    private typealias FakeOutboxing = ComposeModelTests.FakeOutboxing

    /// Returns bytes that are NOT valid UTF-8, which is the whole point: the viewer's decode is
    /// lossy on purpose, and an attachment built through it would corrupt exactly these.
    ///
    /// `@unchecked Sendable` records which account each request named (GRE-205, final review): the
    /// class is only ever touched from the compose model's own actor context in these tests, so there
    /// is no real race, and a plain array keeps the assertion below simple.
    final class FakeRawSource: RawSourceFetching, @unchecked Sendable {
        static let bytes = Data([0x46, 0x72, 0x6F, 0x6D, 0x3A, 0x20, 0xFF, 0xFE, 0x0D, 0x0A])
        private(set) var requestedAccounts: [String] = []
        func rawSource(messageID: String, accountId: String) async throws -> String {
            requestedAccounts.append(accountId)
            return String(decoding: Self.bytes, as: UTF8.self)
        }
        func rawData(messageID: String, accountId: String) async throws -> Data {
            requestedAccounts.append(accountId)
            return Self.bytes
        }
    }

    struct EmptyRawSource: RawSourceFetching {
        func rawSource(messageID: String, accountId: String) async throws -> String { "" }
        func rawData(messageID: String, accountId: String) async throws -> Data { Data() }
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
                                            subject: "Re: the engine",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "original body"), messageID: "m1")
        return s
    }

    private func model(raw: any RawSourceFetching = FakeRawSource()) async throws -> ComposeModel {
        await ComposeModel(intent: .forwardAsAttachment(parentID: "m1"), store: try await store(),
                           composing: FakeComposing(),
                           outbox: FakeOutboxing(), rawSource: raw)
    }

    func testTheOriginalIsAttachedAsAnEml() async throws {
        let m = try await model()
        let attached = try XCTUnwrap(m.attachments.first, "nothing was attached")
        // Named after the ORIGINAL's subject, not the Fwd-prefixed one: the file is the message
        // that was forwarded, and calling it "Fwd: ..." would name it after the envelope.
        XCTAssertEqual(attached.filename, "Re the engine.eml")
        XCTAssertEqual(attached.mimeType, "message/rfc822")
    }

    /// The reason this uses `rawData` and never `rawSource`. A lossy UTF-8 round trip replaces every
    /// byte it cannot decode with U+FFFD, so the `.eml` the recipient opens would be a different
    /// message from the one that was forwarded.
    func testTheBytesAreForwardedExactlyRatherThanThroughTheViewersLossyDecode() async throws {
        let m = try await model()
        XCTAssertEqual(m.attachments.first?.data, FakeRawSource.bytes)

        let lossy = Data(String(decoding: FakeRawSource.bytes, as: UTF8.self).utf8)
        XCTAssertNotEqual(m.attachments.first?.data, lossy,
                          "the fixture no longer distinguishes the two paths, so this proves nothing")
    }

    /// The body stays empty. The original IS the attachment, so quoting it as well would send it
    /// twice, and the subject still says what it is.
    func testTheBodyIsEmptyAndTheSubjectIsPrefixed() async throws {
        let m = try await model()
        XCTAssertTrue(m.body.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      "the original was quoted into the body as well as attached")
        XCTAssertEqual(m.subject, "Fwd: Re: the engine")
    }

    /// GRE-205 final review: on a second account's message, the raw source must be requested with
    /// THAT account, never `Account.migratedID`. Mispairing here would attach (and let the user send)
    /// the wrong account's original message to whoever this forward goes to.
    func testOnASecondAccountsMessageTheRawSourceIsRequestedWithThatAccount() async throws {
        let s = try await store()
        let b = "second"
        try await s.upsertAccount(Account(id: b, email: "b@example.com", sortIndex: 1))
        try await s.upsertThreads([Thread(id: "T2", accountId: b)])
        try await s.upsertMessages([Message(id: "m2", threadId: "T2", sender: "Bo <bo@x.com>",
                                            subject: "Second account mail",
                                            internalDate: Date(timeIntervalSince1970: 2), accountId: b)])
        let raw = FakeRawSource()
        _ = await ComposeModel(intent: .forwardAsAttachment(parentID: "m2", accountId: b), store: s,
                               composing: FakeComposing(),
                               outbox: FakeOutboxing(), rawSource: raw)
        XCTAssertEqual(raw.requestedAccounts, [b])
    }

    /// Best-effort, like the forward re-attach it sits beside. A failure leaves a compose with the
    /// right subject and nothing attached, which the user can see, rather than refusing to open.
    func testAFailedFetchStillOpensACompose() async throws {
        let m = try await model(raw: EmptyRawSource())
        XCTAssertTrue(m.attachments.isEmpty)
        XCTAssertEqual(m.subject, "Fwd: Re: the engine")
    }

    /// It is a new thread and an ordinary send on the wire, with the subject NOT prefixed a second
    /// time: `prefill` already did it, and `.forward` prefixes at send instead.
    func testItSendsAsANewThreadWithTheSubjectPrefixedExactlyOnce() async throws {
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .forwardAsAttachment(parentID: "m1"), store: try await store(),
                                   composing: FakeComposing(),
                                   outbox: ob, rawSource: FakeRawSource())
        m.to = "someone@y.com"
        await m.send()

        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(ob.enqueued?.subject, "Fwd: Re: the engine")
        XCTAssertNil(ob.enqueued?.threadId, "a forward starts a new conversation")
        XCTAssertEqual(ob.enqueued?.attachments.count, 1)
    }
}

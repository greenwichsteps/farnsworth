import XCTest
import Foundation
import GmailAPI
import MailStore
@testable import GmailSync

final class ComposerTests: XCTestCase {
    private func decode(_ b64url: String) -> String {
        var s = b64url.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return String(decoding: Data(base64Encoded: s) ?? Data(), as: UTF8.self)
    }

    func testSendBuildsRawAndDoesNotTouchStore() async throws {
        let api = FakeGmailAPI(); let store = try MailStore()
        let sent = try await Composer(api: api, store: store).send(to: ["a@b.com"], subject: "Hi", text: "yo")
        XCTAssertEqual(sent.id, "sent-1")
        XCTAssertEqual(api.sentRaws.count, 1)
        XCTAssertNil(api.sentRaws[0].threadId)
        XCTAssertTrue(decode(api.sentRaws[0].raw).contains("Subject: Hi"))
    }

    func testReplyDerivesThreadingFromParent() async throws {
        let api = FakeGmailAPI(); let store = try MailStore()
        api.messages = [GmailMessageMeta(id: "P1", threadId: "T-parent", payload: .init(headers: [
            .init(name: "From", value: "boss@corp.com"),
            .init(name: "Subject", value: "Budget"),
            .init(name: "Message-ID", value: "<p1@mail.gmail.com>"),
            .init(name: "References", value: "<root@mail.gmail.com>"),
        ]))]
        let sent = try await Composer(api: api, store: store).reply(toMessageID: "P1", text: "ok")
        XCTAssertEqual(sent.threadId, "T-parent")
        XCTAssertEqual(api.sentRaws.first?.threadId, "T-parent")
        let raw = decode(api.sentRaws[0].raw)
        XCTAssertTrue(raw.contains("To: boss@corp.com"))
        XCTAssertTrue(raw.contains("Subject: Re: Budget"))
        XCTAssertTrue(raw.contains("In-Reply-To: <p1@mail.gmail.com>"))
        XCTAssertTrue(raw.contains("References: <root@mail.gmail.com> <p1@mail.gmail.com>"))
    }

    func testSaveDraftWritesRowThenSendDraftRemovesIt() async throws {
        let api = FakeGmailAPI(); let store = try MailStore()
        let ref = try await Composer(api: api, store: store).saveDraft(to: ["a@b.com"], subject: "Draft", text: "wip")
        XCTAssertEqual(ref.draftId, "draft-1")
        XCTAssertEqual(api.createdDrafts.count, 1)
        let row = try await store.draft(id: "draft-1")
        XCTAssertEqual(row?.id, "draft-1")
        // It used to be nil, and that was a CONSEQUENCE rather than a choice: `draft.messageId` is an
        // FK to `message(id)` and nothing wrote the draft's message locally, so it could not be set.
        // Saving now writes that row first (the optimistic draft, 2026-09-22), so the link is real
        // and `resolveDraftID` has one less round trip to make.
        XCTAssertEqual(row?.messageId, "dmsg-1")

        let sent = try await Composer(api: api, store: store).sendDraft(id: "draft-1")
        XCTAssertEqual(sent.id, "sent-1")
        XCTAssertEqual(api.sentDraftIDs, ["draft-1"])
        let rowAfterSend = try await store.draft(id: "draft-1")
        XCTAssertNil(rowAfterSend)
    }

    func testReplySubjectNotDoubled() {
        XCTAssertEqual(Composer.replySubject("Re: X"), "Re: X")
        XCTAssertEqual(Composer.replySubject("X"), "Re: X")
    }

    func testReplyPrefersReplyToOverFrom() async throws {
        let api = FakeGmailAPI(); let store = try MailStore()
        api.messages = [GmailMessageMeta(id: "P2", threadId: "T-reply", payload: .init(headers: [
            .init(name: "From", value: "sender@corp.com"),
            .init(name: "Reply-To", value: "list@corp.com"),
            .init(name: "Subject", value: "Announcement"),
            .init(name: "Message-ID", value: "<p2@mail.gmail.com>"),
        ]))]
        _ = try await Composer(api: api, store: store).reply(toMessageID: "P2", text: "thanks")
        let raw = decode(api.sentRaws[0].raw)
        XCTAssertTrue(raw.contains("To: list@corp.com"))
        XCTAssertFalse(raw.contains("To: sender@corp.com"))
    }

    func testReplySubjectCaseInsensitiveDedup() {
        XCTAssertEqual(Composer.replySubject("RE: Budget"), "RE: Budget")
        XCTAssertEqual(Composer.replySubject("re: x"), "re: x")
        XCTAssertEqual(Composer.replySubject("Hello"), "Re: Hello")
    }

    func testAddressesParsesNamesAndBareAddrs() {
        XCTAssertEqual(Composer.addresses(in: "Jane Doe <jane@x.com>, bob@y.com"),
                       ["jane@x.com", "bob@y.com"])
        XCTAssertEqual(Composer.addresses(in: ""), [])
        XCTAssertEqual(Composer.addresses(in: "<>"), [])
    }

    private func emails(_ r: (to: [EmailAddress], cc: [EmailAddress], rewrote: Bool)) -> (to: [String], cc: [String]) {
        (r.to.map(\.email), r.cc.map(\.email))
    }

    func testReplyAllRecipientsExcludesSelfAndDedups() {
        let r = emails(Composer.replyRecipients(
            all: true, from: "Jane <jane@x.com>", replyTo: nil,
            to: "me@self.com, Bob <bob@y.com>", cc: "carol@z.com, BOB@y.com",
            selfAddresses: ["me@self.com"]))
        XCTAssertEqual(r.to, ["jane@x.com"])                 // reply goes to the sender
        XCTAssertEqual(r.cc, ["bob@y.com", "carol@z.com"])   // self removed; bob deduped case-insensitively
    }

    func testReplyAllRecipientsPrefersReplyTo() {
        let r = emails(Composer.replyRecipients(all: true, from: "a@x.com", replyTo: "list@x.com",
                                                to: "", cc: "", selfAddresses: ["me@self.com"]))
        XCTAssertEqual(r.to, ["list@x.com"])
    }

    // MARK: - GRE-518 item 6: Gmail's reply rules (founder: "i want gmail's behavior")

    /// Every address of yours drops out, aliases included, not only the account's own. Before, only
    /// one address was known here, so an alias of yours on the thread stayed on the reply.
    func testReplyAllDropsEveryOneOfYourAddresses() {
        let r = emails(Composer.replyRecipients(
            all: true, from: "Jane <jane@x.com>", replyTo: nil,
            to: "me@self.com, Alias <ALIAS@self.com>, bob@y.com", cc: "carol@z.com",
            selfAddresses: ["me@self.com", "alias@self.com"]))
        XCTAssertEqual(r.to, ["jane@x.com"])
        XCTAssertEqual(r.cc, ["bob@y.com", "carol@z.com"], "the alias is yours too, whatever its case")
    }

    /// Replying to a message YOU sent goes to the people you sent it to, as Gmail does, not to you.
    func testReplyAllToYourOwnMessageGoesToItsRecipients() {
        let r = emails(Composer.replyRecipients(
            all: true, from: "Me <me@self.com>", replyTo: nil,
            to: "bob@y.com, Carol <carol@z.com>", cc: "dan@w.com, me@self.com",
            selfAddresses: ["me@self.com"]))
        XCTAssertEqual(r.to, ["bob@y.com", "carol@z.com"])
        XCTAssertEqual(r.cc, ["dan@w.com"])
    }

    func testAPlainReplyToYourOwnMessageGoesToItsRecipients() {
        let r = emails(Composer.replyRecipients(
            all: false, from: "me@self.com", replyTo: nil,
            to: "bob@y.com, carol@z.com", cc: "dan@w.com", selfAddresses: ["me@self.com"]))
        XCTAssertEqual(r.to, ["bob@y.com", "carol@z.com"])
        XCTAssertEqual(r.cc, [], "a plain reply has no Cc")
    }

    /// Sent from one of your aliases is still sent by you.
    func testAMessageFromYourAliasIsYourOwn() {
        let r = emails(Composer.replyRecipients(
            all: false, from: "alias@self.com", replyTo: nil, to: "bob@y.com", cc: nil,
            selfAddresses: ["me@self.com", "alias@self.com"]))
        XCTAssertEqual(r.to, ["bob@y.com"])
    }

    /// Review 2026-09-28 (C3a): a Reply-To naming you AND someone else answered both, so you mailed
    /// yourself. Your addresses drop out of the sender list too, and the context formats what is left.
    func testAReplyToThatIncludesYouAnswersOnlyTheOthers() async throws {
        let r = emails(Composer.replyRecipients(
            all: false, from: "boss@corp.com", replyTo: "me@self.com, Team <team@corp.com>",
            to: "me@self.com", cc: nil, selfAddresses: ["me@self.com"]))
        XCTAssertEqual(r.to, ["team@corp.com"])

        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "p1", threadId: "T", payload: .init(headers: [
            .init(name: "From", value: "boss@corp.com"),
            .init(name: "Reply-To", value: "me@self.com, Team <team@corp.com>"),
            .init(name: "To", value: "me@self.com"),
            .init(name: "Subject", value: "Hi")]))]
        let ctx = try await Composer(api: api, store: try MailStore())
            .replyContext(toMessageID: "p1", all: false, selfAddresses: ["me@self.com"])
        XCTAssertEqual(ctx.to, "Team <team@corp.com>")
    }

    /// A note to yourself has nobody else to answer, so the reply goes back to you rather than to no one.
    func testReplyingToANoteToYourselfStillHasARecipient() {
        let r = emails(Composer.replyRecipients(
            all: true, from: "me@self.com", replyTo: nil, to: "me@self.com", cc: nil,
            selfAddresses: ["me@self.com"]))
        XCTAssertEqual(r.to, ["me@self.com"])
        XCTAssertEqual(r.cc, [])
    }

    func testForwardSubjectPrefixesOnce() {
        XCTAssertEqual(Composer.forwardSubject("Hello"), "Fwd: Hello")
        XCTAssertEqual(Composer.forwardSubject("Fwd: Hello"), "Fwd: Hello")
        XCTAssertEqual(Composer.forwardSubject("fw: Hi"), "fw: Hi")
    }

    func testReplyAllDerivesThreadingAndExcludesSelf() async throws {
        let api = FakeGmailAPI(); let store = try MailStore()
        api.messages = [GmailMessageMeta(id: "P3", threadId: "T-all", payload: .init(headers: [
            .init(name: "From", value: "boss@corp.com"),
            .init(name: "To", value: "me@self.com, Alice <alice@corp.com>"),
            .init(name: "Cc", value: "carol@corp.com"),
            .init(name: "Subject", value: "Roadmap"),
            .init(name: "Message-ID", value: "<p3@mail.gmail.com>"),
            .init(name: "References", value: "<root3@mail.gmail.com>"),
        ]))]
        let sent = try await Composer(api: api, store: store)
            .replyAll(toMessageID: "P3", selfAddresses: ["me@self.com"], text: "ok")
        XCTAssertEqual(sent.threadId, "T-all")
        XCTAssertEqual(api.sentRaws.last?.threadId, "T-all")   // stayed threaded
        let raw = decode(api.sentRaws.last!.raw)
        XCTAssertTrue(raw.contains("To: boss@corp.com"))
        XCTAssertTrue(raw.contains("Subject: Re: Roadmap"))
        XCTAssertTrue(raw.contains("In-Reply-To: <p3@mail.gmail.com>"))
        XCTAssertTrue(raw.contains("Cc: alice@corp.com, carol@corp.com"))
        XCTAssertFalse(raw.contains("me@self.com"))   // self excluded from Cc
    }

    func testForwardDoesNotThreadIntoOriginal() async throws {
        let api = FakeGmailAPI(); let store = try MailStore()
        let sent = try await Composer(api: api, store: store)
            .forward(originalSubject: "Budget", to: ["a@b.com"], text: "fyi")
        XCTAssertNil(api.sentRaws.last?.threadId)   // must NOT thread into the original
        XCTAssertEqual(sent.id, "sent-1")
        let raw = decode(api.sentRaws.last!.raw)
        XCTAssertTrue(raw.contains("Subject: Fwd: Budget"))
        XCTAssertTrue(raw.contains("To: a@b.com"))
    }

    func testFakeSelfAddressReturnsCannedAddress() async throws {
        let api = FakeGmailAPI()
        let addr = try await api.selfAddress()
        XCTAssertEqual(addr, api.fakeSelfAddress)
    }

    func testReplyContextUsesReplyToOverFrom() async throws {
        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "p1", threadId: "T", labelIds: nil, snippet: nil,
            internalDate: nil, sizeEstimate: nil, payload: .init(headers: [
                .init(name: "From", value: "Jane <jane@x.com>"),
                .init(name: "Reply-To", value: "list@x.com"),
                .init(name: "Subject", value: "Hello"),
                .init(name: "Message-ID", value: "<abc@x>")]))]
        let c = Composer(api: api, store: try MailStore())
        let ctx = try await c.replyContext(toMessageID: "p1", all: false, selfAddresses: ["me@self.com"])
        XCTAssertEqual(ctx.to, "list@x.com")                 // Reply-To wins over From
        XCTAssertEqual(ctx.subject, "Re: Hello")
        XCTAssertEqual(ctx.inReplyTo, "<abc@x>")
        XCTAssertEqual(ctx.references, ["<abc@x>"])
        XCTAssertEqual(ctx.threadId, "T")
    }

    /// GRE-512 Task 6 fix 1 (M1): a folded References value (`\r\n ` between ids) splits into the
    /// same ids as an unfolded one on the path every reply takes, with the parent's own id appended.
    func testReplyContextSplitsAFoldedReferencesValue() async throws {
        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "p1", threadId: "T", payload: .init(headers: [
            .init(name: "From", value: "Jane <jane@x.com>"),
            .init(name: "Subject", value: "Hi"),
            .init(name: "Message-ID", value: "<p1@x>"),
            .init(name: "References", value: "<r1@x>\r\n <r2@x>\t<r3@x>")]))]
        let ctx = try await Composer(api: api, store: try MailStore())
            .replyContext(toMessageID: "p1", all: false, selfAddresses: ["me@self.com"])
        XCTAssertEqual(ctx.references, ["<r1@x>", "<r2@x>", "<r3@x>", "<p1@x>"])
        XCTAssertEqual(ctx.inReplyTo, "<p1@x>")
    }

    func testReplyContextAllExcludesSelfAndBuildsCc() async throws {
        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "p1", threadId: "T", labelIds: nil, snippet: nil,
            internalDate: nil, sizeEstimate: nil, payload: .init(headers: [
                .init(name: "From", value: "Jane <jane@x.com>"),
                .init(name: "To", value: "me@self.com, Bob <bob@y.com>"),
                .init(name: "Cc", value: "carol@z.com"),
                .init(name: "Subject", value: "Re: Hi")]))]
        let c = Composer(api: api, store: try MailStore())
        let ctx = try await c.replyContext(toMessageID: "p1", all: true, selfAddresses: ["me@self.com"])
        XCTAssertEqual(ctx.to, "Jane <jane@x.com>")          // raw From (no Reply-To)
        XCTAssertFalse(ctx.cc.contains("me@self.com"))       // self excluded
        XCTAssertTrue(ctx.cc.contains("bob@y.com") && ctx.cc.contains("carol@z.com"))
        XCTAssertEqual(ctx.subject, "Re: Hi")                // already Re:, not doubled
    }

    /// GRE-518 item 6, at the seam the compose window reads: a reply to your own sent message is
    /// addressed to its recipients, names kept, and never to you.
    func testReplyContextToYourOwnMessageAddressesItsRecipients() async throws {
        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "p1", threadId: "T", payload: .init(headers: [
            .init(name: "From", value: "Me <me@self.com>"),
            .init(name: "To", value: "Bob <bob@y.com>, carol@z.com"),
            .init(name: "Cc", value: "dan@w.com"),
            .init(name: "Subject", value: "Plans")]))]
        let c = Composer(api: api, store: try MailStore())
        let reply = try await c.replyContext(toMessageID: "p1", all: false, selfAddresses: ["me@self.com"])
        XCTAssertEqual(reply.to, "Bob <bob@y.com>, carol@z.com")
        XCTAssertEqual(reply.cc, "")
        let all = try await c.replyContext(toMessageID: "p1", all: true, selfAddresses: ["me@self.com"])
        XCTAssertEqual(all.to, "Bob <bob@y.com>, carol@z.com")
        XCTAssertEqual(all.cc, "dan@w.com")
    }

    func testSendWithThreadingPassesThreadIdAndHeaders() async throws {
        let api = FakeGmailAPI()
        let c = Composer(api: api, store: try MailStore())
        _ = try await c.send(to: ["a@b.com"], subject: "S", text: "hi",
                             inReplyTo: "<abc@x>", references: ["<abc@x>"], threadId: "T")
        XCTAssertEqual(api.sentRaws.first?.threadId, "T")     // threaded
    }
}

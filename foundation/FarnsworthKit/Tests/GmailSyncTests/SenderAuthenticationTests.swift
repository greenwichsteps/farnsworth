import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

/// Security review L2: "Always load images from <sender>" is honored only when Gmail's own check
/// confirms the From address's domain. The verdict is read from the FIRST `Authentication-Results`
/// header stamped `mx.google.com` (Gmail adds its own above anything the sender wrote), and passes on
/// `dmarc=pass`, or on DKIM or SPF passing for the From domain itself or a parent or child of it.
final class SenderAuthenticationTests: XCTestCase {
    private typealias H = GmailMessageMeta.Header

    private func verdict(from: String, _ results: String...) -> Bool? {
        SenderAuthentication.confirmed(headers: [H(name: "From", value: from)]
            + results.map { H(name: "Authentication-Results", value: $0) })
    }

    /// Copied from a real GitHub notification (2026-12-08), folding whitespace kept.
    func testARealGmailHeaderWithDMARCPassConfirms() {
        XCTAssertEqual(verdict(from: "\"Greenwich Steps\" <notifications@github.com>", """
            mx.google.com;
                   dkim=pass header.i=@github.com header.s=pf2026 header.b=DCH+G+Jo;
                   spf=pass (google.com: domain of notifications@github.com designates 192.30.252.195 as permitted sender) smtp.mailfrom=notifications@github.com;
                   dmarc=pass (p=QUARANTINE sp=REJECT dis=NONE) header.from=github.com
            """), true)
    }

    /// From a real Gmail-to-Workspace message: `p=NONE` still says the From domain passed, and an
    /// unknown method (`dara`) is ignored.
    func testDMARCPassWithPolicyNoneAndAnUnknownMethodConfirms() {
        XCTAssertEqual(verdict(from: "A <a@gmail.com>", """
            mx.google.com; dkim=pass header.i=@gmail.com header.s=20260707 header.b=F91Gycxa; arc=pass (i=1);
             spf=pass (google.com: domain of a@gmail.com designates 209.85.220.41 as permitted sender) smtp.mailfrom=a@gmail.com;
             dmarc=pass (p=NONE sp=QUARANTINE dis=NONE) header.from=gmail.com; dara=neutral header.i=@greenwichsteps.example
            """), true)
    }

    /// The attack: a forged From of a trusted address, signed and sent from the attacker's own domain.
    func testPassesForAnotherDomainDoNotConfirm() {
        XCTAssertEqual(verdict(from: "news@victim.example", """
            mx.google.com; dkim=pass header.i=@attacker.example header.s=s1;
             spf=pass (google.com: domain of x@attacker.example designates 1.2.3.4 as permitted sender) smtp.mailfrom=x@attacker.example;
             dmarc=fail (p=NONE sp=NONE dis=NONE) header.from=victim.example
            """), false)
    }

    /// A domain with no DMARC record still confirms when its own DKIM signature or SPF passes.
    func testAlignedDKIMOrSPFConfirmsWithoutDMARC() {
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.google.com; dkim=pass header.i=@mail.victim.example; spf=none; dmarc=none"), true,
                       "a subdomain's signature")
        XCTAssertEqual(verdict(from: "news@mail.victim.example",
                               "mx.google.com; dkim=pass header.d=victim.example; dmarc=none"), true,
                       "the parent domain's signature")
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.google.com; spf=pass smtp.mailfrom=bounce@victim.example; dmarc=none"), true)
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.google.com; dkim=fail header.i=@victim.example; spf=softfail smtp.mailfrom=b@victim.example; dmarc=none"), false)
    }

    /// Alignment is by whole labels: `evilvictim.example` is not `victim.example`.
    func testALookalikeDomainIsNotAligned() {
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.google.com; dkim=pass header.i=@evilvictim.example; dmarc=none"), false)
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.google.com; spf=pass smtp.mailfrom=x@victim.example.attacker.example; dmarc=none"), false)
    }

    /// A sender can write its own `Authentication-Results: mx.google.com; dmarc=pass` into the message;
    /// Gmail's real one is above it, and only the first counts.
    func testOnlyTheFirstGmailHeaderCounts() {
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.google.com; dkim=none; spf=fail smtp.mailfrom=x@attacker.example; dmarc=fail header.from=victim.example",
                               "mx.google.com; dmarc=pass header.from=victim.example"), false)
    }

    /// Another server's results are not Gmail's verdict, wherever they sit.
    func testAnotherServersResultsAreIgnored() {
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.attacker.example; dmarc=pass header.from=victim.example"), false)
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.attacker.example; dmarc=pass header.from=victim.example",
                               "mx.google.com; dmarc=pass header.from=victim.example"), true)
    }

    /// Words inside a comment or a quoted address are not results.
    func testCommentsAndQuotedTextAreNotResults() {
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.google.com; spf=fail (dmarc=pass; dkim=pass header.d=victim.example) smtp.mailfrom=x@attacker.example; dmarc=fail"), false)
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.google.com; spf=fail smtp.mailfrom=\"x;dmarc=pass\"@attacker.example; dmarc=fail"), false)
    }

    /// Automated review of `5ab391f0`: `dmarc=pass` is about the domain GMAIL read from the From line.
    /// If our parser reads another one out of the same line (a comment, a second address), that pass is
    /// for the wrong domain, so DMARC counts only when its `header.from` is the domain we read.
    func testDMARCPassMustNameTheDomainWeRead() {
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.google.com; dmarc=pass header.from=attacker.example"), false)
        XCTAssertEqual(verdict(from: "news@victim.example", "mx.google.com; dmarc=pass"), false,
                       "no header.from: nothing ties the pass to this domain")
        XCTAssertEqual(verdict(from: "news@victim.example",
                               "mx.google.com; dmarc=pass header.from=VICTIM.example"), true)
    }

    /// A From line with two addresses has no single sender to confirm.
    func testAFromLineWithTwoAddressesIsNeverConfirmed() {
        XCTAssertEqual(verdict(from: "news@victim.example, x@attacker.example",
                               "mx.google.com; dkim=pass header.d=victim.example; dmarc=pass header.from=victim.example"), false)
    }

    func testCaseDoesNotMatter() {
        XCTAssertEqual(verdict(from: "News <NEWS@Victim.Example>",
                               "MX.Google.com; DKIM=Pass header.i=@VICTIM.example; DMARC=None"), true)
    }

    /// Headers downloaded and no Gmail verdict among them: captured, and not confirmed.
    func testNoVerdictIsUnconfirmed() {
        XCTAssertEqual(verdict(from: "a@victim.example"), false)
        XCTAssertEqual(verdict(from: "", "mx.google.com; dmarc=pass header.from=victim.example"), false, "no From address to confirm")
    }

    /// No header list at all is "not captured" (nil), as `UnsubscribeHeaders` treats it.
    func testNoHeadersIsNotCaptured() {
        XCTAssertNil(SenderAuthentication.confirmed(headers: []))
    }

    func testTheMapperStoresTheVerdict() {
        let meta = GmailMessageMeta(id: "M1", threadId: "T1", payload: .init(headers: [
            .init(name: "From", value: "a@victim.example"),
            .init(name: "Authentication-Results", value: "mx.google.com; dmarc=pass header.from=victim.example"),
        ]))
        XCTAssertEqual(MessageMapper.message(meta, accountId: Account.migratedID).message.senderAuthenticated, true)
        let none = GmailMessageMeta(id: "M2", threadId: "T1", payload: nil)
        XCTAssertNil(MessageMapper.message(none, accountId: Account.migratedID).message.senderAuthenticated)
    }

    /// Mail synced before the verdict was kept gets it when opened, in its own account only.
    func testOpeningAMessageCapturesTheVerdictInItsOwnAccount() async throws {
        let api = FakeGmailAPI()
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@x", sortIndex: 1))
        try await store.upsertThreads([Thread(id: "T1"), Thread(id: "T1", accountId: "second")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1"),
                                        Message(id: "M1", threadId: "T1", accountId: "second")])
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "text/plain", headers: [
            .init(name: "From", value: "a@victim.example"),
            .init(name: "Authentication-Results", value: "mx.google.com; dmarc=fail header.from=victim.example"),
        ], body: .init(data: "aGk"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SAT-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        _ = try await BodyFetcher(api: api, store: store, inlineImageDirectory: dir, accountId: "second")
            .fetchBody(messageID: "M1")
        let b = try await store.message(id: "M1", accountId: "second")
        let a = try await store.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(b?.senderAuthenticated, false)
        XCTAssertNil(a?.senderAuthenticated, "the other account's message with the same id was written")
    }
}

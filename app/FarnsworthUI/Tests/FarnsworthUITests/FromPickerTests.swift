import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

/// The From / alias picker (GRE-199's second half).
///
/// Gmail rejects a From that is not a verified `sendAs`, so the picker offers exactly what
/// `sendAs.list` returned and nothing else. What each choice does to the wire and to the signature is
/// what is tested here.
@MainActor
final class FromPickerTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing
    private typealias FakeOutboxing = ComposeModelTests.FakeOutboxing

    private struct FakeSendAs: SendAsListing {
        var identities: [SendAsIdentity]
        func addresses(accountId: String) async throws -> [SendAsIdentity] { identities }
    }

    private static let primary = SendAsIdentity(email: "lee@x.com", displayName: "Lee Wang",
                                                signatureHTML: "<div>primary sig</div>", isPrimary: true)
    private static let alias = SendAsIdentity(email: "hello@greystoneco.example", displayName: "Greenwich Steps",
                                              signatureHTML: "<div>alias sig</div>")

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
                                            toRecipients: "lee@x.com", subject: "Hi",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "body"), messageID: "m1")
        return s
    }

    private func compose(_ identities: [SendAsIdentity],
                         composing: FakeComposing = FakeComposing(),
                         outbox: FakeOutboxing = FakeOutboxing()) async throws -> ComposeModel {
        let m = await ComposeModel(intent: .new(to: "b@y.com"), store: try await store(),
                                   composing: composing, outbox: outbox,
                                   sendAs: FakeSendAs(identities: identities))
        m.subject = "Hi"
        return m
    }

    /// Founder, 2026-11-11 (Gmail's default): a reply goes from the alias the message came to, with
    /// that alias's signature; mail to the main address still replies from it.
    func testAReplyGoesFromTheAliasTheMessageCameTo() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "m2", threadId: "T", sender: "Jane <jane@x.com>",
                                            toRecipients: "Team <team@y.com>", cc: "Greenwich Steps <HELLO@greystoneco.example>",
                                            subject: "Hi", internalDate: Date(timeIntervalSince1970: 2))])
        try await s.setBody(MessageBody(messageId: "m2", html: nil, plain: "body"), messageID: "m2")
        let toAlias = await ComposeModel(intent: .reply(parentID: "m2"), store: s, composing: FakeComposing(),
                                         outbox: FakeOutboxing(), sendAs: FakeSendAs(identities: [Self.primary, Self.alias]))
        XCTAssertEqual(toAlias.selectedIdentity, Self.alias, "the reply did not go from the alias it came to")
        XCTAssertEqual(toAlias.signatureHTML, "<div>alias sig</div>")
        let toMain = await ComposeModel(intent: .reply(parentID: "m1"), store: s, composing: FakeComposing(),
                                        outbox: FakeOutboxing(), sendAs: FakeSendAs(identities: [Self.primary, Self.alias]))
        XCTAssertEqual(toMain.selectedIdentity, Self.primary)
    }

    /// With the main address on the message too, it wins: a sender cannot steer the reply onto an
    /// alias by naming it in Cc.
    func testTheMainAddressWinsWhenBothAreOnTheMessage() {
        let both = ["jane@x.com", "lee@x.com", "hello@greystoneco.example"]
        XCTAssertNil(SignatureChoice.addressed(in: [Self.primary, Self.alias], addresses: both))
        XCTAssertEqual(SignatureChoice.addressed(in: [Self.primary, Self.alias], addresses: ["HELLO@greystoneco.example"]), Self.alias)
    }

    // MARK: Gmail's default "Send mail as" (review 3-compose-send #2)

    private static let defaultAlias = SendAsIdentity(email: "hello@greystoneco.example", displayName: "Greenwich Steps",
                                                     signatureHTML: "<div>alias sig</div>", isDefault: true)

    /// "Make default" in Gmail's settings: a new message starts from that address, with its signature,
    /// and names it in its From header.
    func testANewMessageStartsFromGmailsDefaultAddress() async throws {
        let ob = FakeOutboxing()
        let m = try await compose([Self.primary, Self.defaultAlias], outbox: ob)
        XCTAssertEqual(m.selectedIdentity, Self.defaultAlias)
        XCTAssertEqual(m.signatureHTML, "<div>alias sig</div>")
        await m.send()
        XCTAssertEqual(ob.lastFrom, .some("Greenwich Steps <hello@greystoneco.example>"))
    }

    /// Mail that came to the main address still replies from it when an alias is the default, and the
    /// From is then written out: with no From, Gmail might fill in the default instead.
    func testAReplyToTheMainAddressGoesFromItWhenAnAliasIsTheDefault() async throws {
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(), composing: FakeComposing(),
                                   outbox: ob, sendAs: FakeSendAs(identities: [Self.primary, Self.defaultAlias]))
        XCTAssertEqual(m.selectedIdentity, Self.primary)
        XCTAssertEqual(m.signatureHTML, "<div>primary sig</div>")
        await m.send()
        XCTAssertEqual(ob.lastFrom, .some("Lee Wang <lee@x.com>"))
    }

    /// Mail that came to neither (a list, a Bcc) replies from the default, as Gmail does.
    func testAReplyToNeitherAddressGoesFromTheDefault() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "m3", threadId: "T", sender: "List <list@z.com>",
                                            toRecipients: "list@z.com", subject: "Hi",
                                            internalDate: Date(timeIntervalSince1970: 3))])
        try await s.setBody(MessageBody(messageId: "m3", html: nil, plain: "body"), messageID: "m3")
        let m = await ComposeModel(intent: .reply(parentID: "m3"), store: s, composing: FakeComposing(),
                                   outbox: FakeOutboxing(), sendAs: FakeSendAs(identities: [Self.primary, Self.defaultAlias]))
        XCTAssertEqual(m.selectedIdentity, Self.defaultAlias)
    }

    /// The primary as the default (the usual case) still sends with no From header, as before.
    func testThePrimaryAsTheDefaultStillSendsNoFrom() async throws {
        let ob = FakeOutboxing()
        let primaryDefault = SendAsIdentity(email: "lee@x.com", displayName: "Lee Wang",
                                            signatureHTML: "<div>primary sig</div>", isPrimary: true, isDefault: true)
        let m = try await compose([primaryDefault, Self.alias], outbox: ob)
        XCTAssertEqual(m.selectedIdentity, primaryDefault)
        await m.send()
        XCTAssertEqual(ob.lastFrom, .some(nil))
    }

    func testItStartsOnThePrimaryWithThePrimarysSignature() async throws {
        let m = try await compose([Self.primary, Self.alias])
        XCTAssertEqual(m.selectedIdentity, Self.primary)
        XCTAssertEqual(m.signatureHTML, "<div>primary sig</div>")
        XCTAssertTrue(m.canChooseIdentity)
    }

    /// One address is not a choice. The row would otherwise sit above every compose doing nothing.
    func testASingleAddressAccountOffersNoChoice() async throws {
        let m = try await compose([Self.primary])
        XCTAssertFalse(m.canChooseIdentity)
        XCTAssertEqual(m.selectedIdentity, Self.primary)
    }

    /// Every send before the picker existed carried no From and Gmail filled it in. Nothing about
    /// that needed changing, so the primary still sends none.
    func testThePrimarySendsNoFromHeader() async throws {
        let ob = FakeOutboxing()
        let m = try await compose([Self.primary, Self.alias], outbox: ob)
        await m.send()
        let from = try XCTUnwrap(ob.lastFrom, "enqueue was never called")
        XCTAssertNil(from, "a From header appeared on an ordinary send")
    }

    func testAnAliasSendsAsItself() async throws {
        let ob = FakeOutboxing()
        let m = try await compose([Self.primary, Self.alias], outbox: ob)
        await m.selectIdentity(Self.alias)
        await m.send()
        let from = try XCTUnwrap(ob.lastFrom)
        XCTAssertEqual(from, "Greenwich Steps <hello@greystoneco.example>")
    }

    /// `MIMEBuilder` passes an ASCII display name through verbatim, so a name with a comma must be
    /// quoted before it gets there or the header parses as two senders.
    func testADisplayNameWithACommaIsQuoted() async throws {
        let ob = FakeOutboxing()
        let comma = SendAsIdentity(email: "lee@x.com", displayName: "Wang, Lee")
        let m = try await compose([Self.primary, comma], outbox: ob)
        await m.selectIdentity(comma)
        await m.send()
        let from = try XCTUnwrap(ob.lastFrom)
        XCTAssertEqual(from, "\"Wang, Lee\" <lee@x.com>")
    }

    /// In Gmail a signature belongs to the address, not to the message, so it has to move with the
    /// choice. Leaving the primary's signature on a message sent from an alias is the defect.
    ///
    /// **On a real account this may mostly mean "clears it".** `SendAsIdentity.signatureHTML` records
    /// the live observation (2026-09-23) that Gmail returns an empty signature for any `sendAs` that
    /// is not the signature default, so picking an alias usually removes the block and picking the
    /// primary back restores it. The rule here is still the right one; Gmail's data is the limit, and
    /// this fixture gives the alias a signature that a real account may never supply.
    func testTheSignatureFollowsTheAddress() async throws {
        let m = try await compose([Self.primary, Self.alias])
        await m.selectIdentity(Self.alias)
        XCTAssertEqual(m.signatureHTML, "<div>alias sig</div>")
        await m.selectIdentity(Self.primary)
        XCTAssertEqual(m.signatureHTML, "<div>primary sig</div>")
    }

    /// Gmail returns an empty signature for any address that is not the signature default, so this is
    /// the COMMON case, not an edge. A blank block above the quote is worse than nothing.
    func testAnAliasWithNoSignatureLeavesNoEmptyBlock() async throws {
        let bare = SendAsIdentity(email: "bare@x.com", signatureHTML: "   ")
        let m = try await compose([Self.primary, bare])
        await m.selectIdentity(bare)
        XCTAssertNil(m.signatureHTML)
        XCTAssertFalse(m.hasSignature)
    }

    /// The draft has to carry the alias too, or an autosave between choosing and sending writes the
    /// message back as the primary.
    func testTheDraftIsWrittenWithTheChosenAddress() async throws {
        let c = FakeComposing()
        let m = try await compose([Self.primary, Self.alias], composing: c)
        await m.selectIdentity(Self.alias)
        m.body = NSAttributedString(string: "hello")
        await m.saveDraftNow()
        let from = try XCTUnwrap(c.lastDraftFrom, "no draft was written")
        XCTAssertEqual(from, "Greenwich Steps <hello@greystoneco.example>")
    }

    // MARK: what the review found (2026-09-23)

    /// Choosing an address IS an edit. It was left out of the dirty comparison, so `saveDraftNow`
    /// bailed and the picker was a silent no-op on the one intent that reads the draft back off the
    /// server: pick an alias on a reopened draft, press Send, and it went from the old address.
    func testChoosingAnAddressIsAnEditOnItsOwn() async throws {
        let c = FakeComposing()
        // Built directly, NOT through `compose`, because that helper types a subject: the point here
        // is that the address alone is enough.
        let m = await ComposeModel(intent: .new(to: "b@y.com"), store: try await store(),
                                   composing: c, outbox: FakeOutboxing(),
                                   sendAs: FakeSendAs(identities: [Self.primary, Self.alias]))
        XCTAssertFalse(m.isDirty)

        await m.selectIdentity(Self.alias)

        XCTAssertTrue(m.isDirty, "switching address did not count as work")
        await m.saveDraftNow()
        let from = try XCTUnwrap(c.lastDraftFrom, "nothing was written, so the choice was lost")
        XCTAssertEqual(from, "Greenwich Steps <hello@greystoneco.example>")
    }

    /// `updateDraft` REPLACES Gmail's copy, so a draft reopened with the picker reset to the primary
    /// lost its From on the first keystroke. Compose from an alias, save, reopen, type one character,
    /// send: it went from the primary.
    func testReopeningADraftRestoresTheAddressItWasWrittenFrom() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "D")])
        try await s.upsertMessages([Message(id: "d1", threadId: "D",
                                            sender: "Greenwich Steps <hello@greystoneco.example>",
                                            toRecipients: "a@x.com", subject: "draft")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT")])
        let c = FakeComposing()
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: s, composing: c, outbox: FakeOutboxing(),
                                   sendAs: FakeSendAs(identities: [Self.primary, Self.alias]))

        XCTAssertEqual(m.selectedIdentity, Self.alias)
        XCTAssertEqual(m.signatureHTML, "<div>alias sig</div>", "the signature reset with the address")

        m.subject = "draft edited"
        await m.saveDraftNow()
        let from = try XCTUnwrap(c.lastDraftFrom)
        XCTAssertEqual(from, "Greenwich Steps <hello@greystoneco.example>",
                       "one keystroke rewrote an alias draft as the primary")
    }

    // MARK: From addresses that could not be read at open (review 3-compose-send #3)

    /// Fails its first `failures` reads, then answers.
    private final class FlakySendAs: SendAsListing, @unchecked Sendable {
        struct Offline: Error {}
        let identities: [SendAsIdentity]
        var failures: Int
        init(_ identities: [SendAsIdentity], failures: Int) { self.identities = identities; self.failures = failures }
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            if failures > 0 { failures -= 1; throw Offline() }
            return identities
        }
    }

    private func aliasDraftStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "D")])
        try await s.upsertMessages([Message(id: "d1", threadId: "D",
                                            sender: "Greenwich Steps <hello@greystoneco.example>",
                                            toRecipients: "a@x.com", subject: "draft")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT")])
        return s
    }

    /// An alias draft reopened while the addresses cannot be read keeps its own From on the next save.
    func testAnAliasDraftKeepsItsFromWhenTheAddressesCannotBeRead() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: try await aliasDraftStore(),
                                   composing: c, outbox: FakeOutboxing(),
                                   sendAs: FlakySendAs([Self.primary, Self.alias], failures: 100))
        XCTAssertTrue(m.identitiesUnavailable)
        XCTAssertNotNil(m.fromUnavailableNotice)
        m.subject = "draft edited"
        await m.saveDraftNow()
        let from = try XCTUnwrap(c.lastDraftFrom)
        XCTAssertEqual(from, "Greenwich Steps <hello@greystoneco.example>",
                       "a save without the address list rewrote an alias draft as the primary")
    }

    /// Send refuses while the From is unknown, rather than going from the primary.
    func testSendWaitsWhileTheAddressesCannotBeRead() async throws {
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .new(to: "b@y.com"), store: try await store(), composing: FakeComposing(),
                                   outbox: ob, sendAs: FlakySendAs([Self.primary, Self.defaultAlias], failures: 100))
        m.subject = "Hi"
        await m.send()
        XCTAssertEqual(m.sendState, .failed(ComposeModel.fromUnavailableMessage))
        XCTAssertNil(ob.enqueued)
    }

    /// A read that works at Send picks the address an ordinary open would have, and sends from it.
    func testSendReadsTheAddressesAgainAndUsesTheAliasAReplyCameTo() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "m2", threadId: "T", sender: "Jane <jane@x.com>",
                                            toRecipients: "hello@greystoneco.example", subject: "Hi",
                                            internalDate: Date(timeIntervalSince1970: 2))])
        try await s.setBody(MessageBody(messageId: "m2", html: nil, plain: "body"), messageID: "m2")
        let ob = FakeOutboxing()
        let m = await ComposeModel(intent: .reply(parentID: "m2"), store: s, composing: FakeComposing(),
                                   outbox: ob, sendAs: FlakySendAs([Self.primary, Self.alias], failures: 1))
        XCTAssertNil(m.selectedIdentity)
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(m.selectedIdentity, Self.alias)
        XCTAssertEqual(ob.lastFrom, .some("Greenwich Steps <hello@greystoneco.example>"))
        XCTAssertNil(m.fromUnavailableNotice)
    }

    /// The fixture's `sender` is what the app itself now writes: `Composer.placeLocally` records the
    /// From on the optimistic local row (see `DraftSenderTests`), so this is the row a draft has from
    /// the moment it is saved, not only after a sync ingests it. While that row's sender was always
    /// nil, this passed and the real flow — save from an alias, reopen within the poll interval — was
    /// still broken (review N2).
    ///
    /// A header naming an address the account can no longer send as must not select anything, or the
    /// picker would show an address that is not in its own list.
    func testAnUnknownFromLeavesTheChoiceOnTheDefault() async throws {
        XCTAssertNil(ComposeModel.identity(matching: "gone@old.com", in: [Self.primary, Self.alias]))
        XCTAssertEqual(ComposeModel.identity(matching: "Greenwich Steps <HELLO@GreystoneCo.example>",
                                             in: [Self.primary, Self.alias]),
                       Self.alias, "matched case-sensitively; Gmail's own addresses are not")
    }

    /// Discard puts the address back with everything else, or the compose is left on the alias it was
    /// about to abandon and `isDirty` stays true, which is the whole point of the reset.
    func testDiscardRevertsTheAddressToo() async throws {
        let m = try await compose([Self.primary, Self.alias])
        await m.selectIdentity(Self.alias)
        await m.discardChanges()
        XCTAssertEqual(m.selectedIdentity, Self.primary)
        XCTAssertFalse(m.isDirty)
    }

    /// Prefill must not look like typing. Seeding the identity through the same path the user takes
    /// would schedule an autosave on a compose nobody has touched, which is GRE-469's defect.
    func testOpeningAComposeDoesNotScheduleAnAutosave() async throws {
        let m = try await compose([Self.primary, Self.alias])
        XCTAssertNil(m.autosaveTask, "prefill armed the autosave by choosing an address")
    }

    func testChoosingAnAddressDoesScheduleOne() async throws {
        let m = try await compose([Self.primary, Self.alias])
        await m.selectIdentity(Self.alias)
        XCTAssertNotNil(m.autosaveTask)
        m.autosaveTask?.cancel()
    }
}

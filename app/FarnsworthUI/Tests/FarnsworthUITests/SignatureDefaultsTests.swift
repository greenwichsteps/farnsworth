import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

/// When a signature goes on without being asked for (GRE-508).
final class SignatureUseTests: XCTestCase {
    func testAlwaysAndNeverAreUnconditional() {
        for isReply in [true, false] {
            XCTAssertTrue(SignatureUse.always.includesSignature(isReply: isReply))
            XCTAssertFalse(SignatureUse.never.includesSignature(isReply: isReply))
        }
    }

    /// The common ask: introduce yourself once, then stop.
    func testNewMessagesOnly() {
        XCTAssertTrue(SignatureUse.newMessagesOnly.includesSignature(isReply: false))
        XCTAssertFalse(SignatureUse.newMessagesOnly.includesSignature(isReply: true))
    }

    func testRepliesOnly() {
        XCTAssertFalse(SignatureUse.repliesOnly.includesSignature(isReply: false))
        XCTAssertTrue(SignatureUse.repliesOnly.includesSignature(isReply: true))
    }

    /// What the app did before this setting existed. An upgrade must change nothing until asked.
    func testTheDefaultIsWhatTheAppAlreadyDid() {
        XCTAssertEqual(SignatureUse.defaultValue, .always)
    }

    /// A FORWARD is a reply for this purpose: it carries someone else's words and continues a
    /// conversation. Treating it as new puts a full introduction on top of a message the recipient
    /// is meant to read.
    func testAForwardCountsAsAReplyAndANewMessageDoesNot() {
        XCTAssertTrue(ComposeModel.isReply(.forward(parentID: "m1")))
        XCTAssertTrue(ComposeModel.isReply(.forwardAsAttachment(parentID: "m1")))
        XCTAssertTrue(ComposeModel.isReply(.reply(parentID: "m1")))
        XCTAssertTrue(ComposeModel.isReply(.replyAll(parentID: "m1")))
        XCTAssertFalse(ComposeModel.isReply(.new(to: "")))
    }

    /// A reopened draft could be either and the store does not say which. New is the conservative
    /// answer: a signature that should not be there is visible and one keystroke away; one that is
    /// missing is neither.
    func testAReopenedDraftIsTreatedAsNew() {
        XCTAssertFalse(ComposeModel.isReply(.editDraft(messageID: "d1")))
    }
}

/// The rule reaching a real compose.
@MainActor
final class SignatureDefaultsTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing

    private struct FakeSendAs: SendAsListing {
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            [SendAsIdentity(email: "me@x.com", signatureHTML: "<div>Lee</div>", isPrimary: true)]
        }
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
                                            subject: "Hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "body"), messageID: "m1")
        return s
    }

    private func compose(_ intent: ComposeModel.Intent, _ use: SignatureUse) async throws -> ComposeModel {
        await ComposeModel(intent: intent, store: try await store(), composing: FakeComposing(), sendAs: FakeSendAs(), signatureUse: use)
    }

    func testNewMessagesOnlyLeavesAReplyUnsigned() async throws {
        let new = try await compose(.new(to: "a@b.com"), .newMessagesOnly)
        XCTAssertTrue(new.includeSignature)
        let reply = try await compose(.reply(parentID: "m1"), .newMessagesOnly)
        XCTAssertFalse(reply.includeSignature)
    }

    func testNeverLeavesEvenANewMessageUnsigned() async throws {
        let m = try await compose(.new(to: "a@b.com"), .never)
        XCTAssertFalse(m.includeSignature)
        XCTAssertTrue(m.hasSignature, "the signature still EXISTS; the setting only decides whether it goes on")
    }

    /// The setting is a starting point, not a lock. Turning it back on for one message is the whole
    /// reason the control stays in the compose window.
    func testTheUserCanStillTurnItOnForOneMessage() async throws {
        let m = try await compose(.reply(parentID: "m1"), .newMessagesOnly)
        XCTAssertFalse(m.includeSignature)
        m.includeSignature = true
        XCTAssertTrue(m.includeSignature)
    }

    /// A setting that changes the signature must not make a compose look edited, or Escape starts
    /// prompting about work nobody did (GRE-469's shape).
    ///
    /// It holds for a reason worth writing down, because an earlier version of this test claimed a
    /// different one and a mutation proved it wrong: it is NOT about where the rule is applied
    /// relative to the `prefilled` snapshot, which makes no difference at all. `includeSignature` is
    /// simply not part of that snapshot, because it is not part of the draft — the signature is added
    /// at SEND time and never enters the body, so a saved draft cannot record the choice either way.
    func testApplyingItDoesNotMakeAFreshComposeDirty() async throws {
        for use in SignatureUse.allCases {
            let m = try await compose(.reply(parentID: "m1"), use)
            XCTAssertFalse(m.isDirty, "\(use) made a compose nobody had touched look edited")
            XCTAssertNil(m.autosaveTask, "\(use) armed the autosave")
        }
    }

    /// And toggling it by hand is not an edit either, for the same reason. Deliberately different
    /// from choosing an ADDRESS, which IS an edit and does schedule a save: that one changes the
    /// draft Gmail holds, this one cannot.
    func testTogglingItByHandIsNotAnEditEither() async throws {
        let m = try await compose(.new(to: "a@b.com"), .always)
        XCTAssertFalse(m.isDirty)
        m.includeSignature = false
        XCTAssertFalse(m.isDirty, "the signature toggle started arming autosaves it cannot persist")
    }
}

/// When a signature goes on is per address (founder, 2026-12-01), set in Settings > Signatures; the old app-wide choice stays the fallback, so nothing
/// changes for an address nobody has set.
@MainActor
final class SignatureUsePerAddressTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing

    func testTheTwoCheckboxesMapOntoTheFourChoices() {
        XCTAssertEqual(SignatureUse(newMessages: true, replies: true), .always)
        XCTAssertEqual(SignatureUse(newMessages: true, replies: false), .newMessagesOnly)
        XCTAssertEqual(SignatureUse(newMessages: false, replies: true), .repliesOnly)
        XCTAssertEqual(SignatureUse(newMessages: false, replies: false), .never)
        for use in SignatureUse.allCases {
            XCTAssertEqual(SignatureUse(newMessages: use.newMessages, replies: use.replies), use)
        }
    }

    func testAnAddressesOwnChoiceWinsAndTheAppWideOneIsTheFallback() {
        let defaults = UserDefaults(suiteName: "sig-\(UUID())")!
        defaults.set(SignatureUse.newMessagesOnly.rawValue, forKey: SignatureUse.storageKey)
        XCTAssertEqual(SignatureUse.forAddress("me@x.com", defaults: defaults), .newMessagesOnly)
        SignatureUse.set(.never, for: "Me@X.com", defaults: defaults)
        XCTAssertEqual(SignatureUse.forAddress("me@x.com", defaults: defaults), .never, "addresses match in any case")
        XCTAssertEqual(SignatureUse.forAddress("other@x.com", defaults: defaults), .newMessagesOnly)
        XCTAssertEqual(SignatureUse.forAddress("other@x.com", defaults: UserDefaults(suiteName: "sig-\(UUID())")!),
                       .always, "nothing set anywhere: what the app always did")
    }

    private struct TwoAddresses: SendAsListing {
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            [SendAsIdentity(email: "me@x.com", signatureHTML: "<div>Lee</div>", isPrimary: true),
             SendAsIdentity(email: "alias@x.com", signatureHTML: "<div>Alias</div>", isPrimary: false)]
        }
    }

    func testANewMessageFollowsItsFromAddress() async throws {
        let s = try MailStore()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: s, composing: FakeComposing(),
                                   sendAs: TwoAddresses(), signatureUse: .always,
                                   signatureUseByAddress: ["me@x.com": .repliesOnly])
        XCTAssertFalse(m.includeSignature, "me@x.com signs replies only")
    }
}

@MainActor
final class SignatureUseFromChangeTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing
    private struct TwoAddresses: SendAsListing {
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            [SendAsIdentity(email: "me@x.com", signatureHTML: "<div>Lee</div>", isPrimary: true),
             SendAsIdentity(email: "alias@x.com", signatureHTML: "<div>Alias</div>", isPrimary: false)]
        }
    }

    /// Another From with a different rule applies that rule; one with the same rule leaves the user's
    /// own on or off alone.
    func testChangingFromAppliesTheNewAddressesRuleOnlyWhenItDiffers() async throws {
        let s = try MailStore()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: s, composing: FakeComposing(),
                                   sendAs: TwoAddresses(), signatureUse: .always,
                                   signatureUseByAddress: ["me@x.com": .repliesOnly])
        XCTAssertFalse(m.includeSignature)
        let alias = try XCTUnwrap(m.identities.first { $0.email == "alias@x.com" })
        await m.selectIdentity(alias, accountId: m.sendingAccountId)
        XCTAssertTrue(m.includeSignature, "alias@x.com falls back to always")
        m.includeSignature = false
        let sameRule = await ComposeModel(intent: .new(to: "a@b.com"), store: s, composing: FakeComposing(),
                                          sendAs: TwoAddresses(), signatureUse: .always)
        sameRule.includeSignature = false
        await sameRule.selectIdentity(try XCTUnwrap(sameRule.identities.first { $0.email == "alias@x.com" }),
                                      accountId: sameRule.sendingAccountId)
        XCTAssertFalse(sameRule.includeSignature, "same rule: the user's own off stays off")
    }
}

/// A reply to mail addressed to an alias sends from that alias, and follows the alias's own rule rather
/// than the primary address's (review 2026-12-01).
@MainActor
final class SignatureUseAliasReplyTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing
    private struct TwoAddresses: SendAsListing {
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            [SendAsIdentity(email: "me@x.com", signatureHTML: "<div>Lee</div>", isPrimary: true),
             SendAsIdentity(email: "alias@x.com", signatureHTML: "<div>Alias</div>", isPrimary: false)]
        }
    }

    func testAReplyToAnAliasUsesTheAliasesRule() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@y.com>",
                                            toRecipients: "alias@x.com", subject: "Hi",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "body"), messageID: "m1")
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: s, composing: FakeComposing(),
                                   sendAs: TwoAddresses(), signatureUse: .always,
                                   signatureUseByAddress: ["alias@x.com": .never])
        XCTAssertEqual(m.selectedIdentity?.email, "alias@x.com")
        XCTAssertFalse(m.includeSignature, "the alias signs nothing")
    }
}

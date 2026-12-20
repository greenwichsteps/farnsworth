import MailStore
@testable import FarnsworthUI

/// Test-only one-account spellings for `ComposeModel.Intent` cases that predate carrying the account
/// (fix round 1 on GRE-205 Task 8: `Intent` now names the account alongside every message id it
/// carries, since every real construction site already has the message in hand -- see the enum's own
/// doc comment). Production has none of these on purpose. A multi-account test must pass `accountId:`
/// explicitly and use the real case.
///
/// Each is a distinct overload (different argument count/labels from the case it stands in for), not
/// a default parameter: Swift enum cases cannot take default associated values, so this is the same
/// shape `TestStoreShorthand.swift` uses for `MailStore` methods, one level up.
extension ComposeModel.Intent {
    /// `.new` gained its account in GRE-512 (the account a new message starts out sending from).
    static func new(to: String) -> Self { .new(to: to, accountId: Account.migratedID) }
    static func reply(parentID: String) -> Self { .reply(parentID: parentID, accountId: Account.migratedID) }
    static func replyAll(parentID: String) -> Self { .replyAll(parentID: parentID, accountId: Account.migratedID) }
    static func forward(parentID: String) -> Self { .forward(parentID: parentID, accountId: Account.migratedID) }
    static func forwardAsAttachment(parentID: String) -> Self {
        .forwardAsAttachment(parentID: parentID, accountId: Account.migratedID)
    }
    static func editDraft(messageID: String) -> Self { .editDraft(messageID: messageID, accountId: Account.migratedID) }
}

/// Test-only single-account spelling for `ComposeModel.selectIdentity`, which gained an `accountId`
/// in GRE-512 Task 3 (choosing an identity in ANOTHER account moves the sending account and, per spec
/// 2.5, a saved draft). A single-account test is never choosing a different account, so it always
/// means "this identity, in whichever account is already sending" -- reading `sendingAccountId` back
/// off the model rather than hardcoding `Account.migratedID`, so this stays correct even for a test
/// whose fixture happens to name a different one. A genuine account switch must call the real
/// two-argument method and name the account explicitly.
extension ComposeModel {
    func selectIdentity(_ identity: SendAsIdentity) async {
        await selectIdentity(identity, accountId: sendingAccountId)
    }
}

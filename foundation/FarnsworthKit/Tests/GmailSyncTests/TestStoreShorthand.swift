import Foundation
@testable import MailStore
import GmailAPI
import Compose
@testable import GmailSync

/// Test-only one-account spellings for fixtures that predate account scoping (GRE-205 Task 8).
///
/// Production has none of these on purpose: every bare-id method was deleted along with the
/// lowest-account guess it relied on, so a real caller cannot forget to name its account. A
/// single-account test fixture still wants to write and read its one account's mail without typing
/// `accountId: Account.migratedID` at every call site, so these forward to the migrated account and
/// nothing else. A multi-account test must pass `accountId:` explicitly and call the real, scoped
/// method instead of these. Same content as `MailStoreTests/TestStoreShorthand.swift`; each test
/// target needs its own copy.
extension MailStore {
    func message(id: String) async throws -> Message? {
        try await message(id: id, accountId: Account.migratedID)
    }
    func messages(inThread threadID: String) async throws -> [Message] {
        try await messages(inThread: threadID, accountId: Account.migratedID)
    }
    func messages(withLabel labelID: String) async throws -> [Message] {
        try await messages(withLabel: labelID, accountId: Account.migratedID)
    }
    func body(messageID: String) async throws -> MessageBody? {
        try await body(messageID: messageID, accountId: Account.migratedID)
    }
    func attachments(forMessage messageID: String) async throws -> [Attachment] {
        try await attachments(forMessage: messageID, accountId: Account.migratedID)
    }
    func draft(id: String) async throws -> Draft? {
        try await draft(id: id, accountId: Account.migratedID)
    }
    func inlineImages(forMessage messageID: String) async throws -> [String: InlineImage] {
        try await inlineImages(forMessage: messageID, accountId: Account.migratedID)
    }
    func labelIDs(forMessage messageID: String) async throws -> Set<String> {
        try await labelIDs(forMessage: messageID, accountId: Account.migratedID)
    }
    @discardableResult
    func applyLabelChange(messageID: String, add: [String], remove: [String]) async throws -> MessageLabelDelta {
        try await applyLabelChange(messageID: messageID, accountId: Account.migratedID, add: add, remove: remove)
    }
    func archive(messageID: String) async throws {
        try await archive(messageID: messageID, accountId: Account.migratedID)
    }
    func setStarred(messageID: String, _ starred: Bool) async throws {
        try await setStarred(messageID: messageID, accountId: Account.migratedID, starred)
    }
    @discardableResult
    func trash(messageID: String) async throws -> MessageLabelDelta {
        try await trash(messageID: messageID, accountId: Account.migratedID)
    }
    @discardableResult
    func untrash(messageID: String) async throws -> Bool {
        try await untrash(messageID: messageID, accountId: Account.migratedID)
    }
}

/// `MessageLabel(messageId:labelId:)` without an account: the same one-account shorthand, for a
/// fixture built directly from the struct rather than through a store method.
extension MessageLabel {
    init(messageId: String, labelId: String) {
        self.init(messageId: messageId, labelId: labelId, accountId: Account.migratedID)
    }
}

/// `Composer(api:store:)` without an account: the same one-account shorthand (GRE-512), for the many
/// existing Composer fixtures that predate account scoping. A multi-account test must pass
/// `accountId:` explicitly and call the real initializer instead of this one.
extension Composer {
    init(api: any GmailAPIClient, store: MailStore, builder: MIMEBuilder = MIMEBuilder()) {
        self.init(api: api, store: store, accountId: Account.migratedID, builder: builder)
    }
}

import MailStore

/// Test-only one-account spellings for fixtures that predate account scoping (GRE-205 Task 8).
///
/// Production has none of these on purpose: every bare-id method was deleted along with the
/// lowest-account guess it relied on, so a real caller cannot forget to name its account. A
/// single-account test fixture still wants to write and read its one account's mail without typing
/// `accountId: Account.migratedID` at every call site, so these forward to the migrated account and
/// nothing else. A multi-account test must pass `accountId:` explicitly and call the real, scoped
/// method instead of these. Same content (minus the methods this target never calls bare) as
/// `MailStoreTests/TestStoreShorthand.swift`; every test target needs its own copy, and this one
/// imports `MailStore` without `@testable` since these methods are public there.
extension MailStore {
    func messages(withLabel labelID: String) async throws -> [Message] {
        try await messages(withLabel: labelID, accountId: Account.migratedID)
    }
    func messageIDs(inThread threadID: String, withLabel labelID: String) async throws -> Set<String> {
        try await messageIDs(inThread: threadID, accountId: Account.migratedID, withLabel: labelID)
    }
    func starredMessageIDs(inThread threadID: String) async throws -> Set<String> {
        try await starredMessageIDs(inThread: threadID, accountId: Account.migratedID)
    }
    func labelIDs(inThread threadID: String) async throws -> Set<String> {
        try await labelIDs(inThread: threadID, accountId: Account.migratedID)
    }
    func labelIDs(forMessage messageID: String) async throws -> Set<String> {
        try await labelIDs(forMessage: messageID, accountId: Account.migratedID)
    }
    @discardableResult
    func applyLabelChange(messageID: String, add: [String], remove: [String]) async throws -> MessageLabelDelta {
        try await applyLabelChange(messageID: messageID, accountId: Account.migratedID, add: add, remove: remove)
    }
    @discardableResult
    func applyLabelChange(threadID: String, add: [String], remove: [String]) async throws -> [MessageLabelDelta] {
        try await applyLabelChange(threadID: threadID, accountId: Account.migratedID, add: add, remove: remove)
    }
    func revertLabelChange(messageID: String, add: [String], remove: [String]) async throws {
        try await revertLabelChange(messageID: messageID, accountId: Account.migratedID, add: add, remove: remove)
    }
    @discardableResult
    func toggleLabel(messageID: String, labelID: String) async throws -> Bool {
        try await toggleLabel(messageID: messageID, accountId: Account.migratedID, labelID: labelID)
    }
    func deleteMessages(ids: [String]) async throws {
        try await deleteMessages(ids: ids, accountId: Account.migratedID)
    }
}

/// `MessageLabel(messageId:labelId:)` without an account: the same one-account shorthand, for a
/// fixture built directly from the struct rather than through a store method.
extension MessageLabel {
    init(messageId: String, labelId: String) {
        self.init(messageId: messageId, labelId: labelId, accountId: Account.migratedID)
    }
}

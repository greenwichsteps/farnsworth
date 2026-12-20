@testable import MailStore

/// Test-only one-account spellings for fixtures that predate account scoping (GRE-205 Task 8).
///
/// Production has none of these on purpose: every bare-id method was deleted along with the
/// lowest-account guess it relied on, so a real caller cannot forget to name its account. A
/// single-account test fixture still wants to write and read its one account's mail without typing
/// `accountId: Account.migratedID` at every call site, so these forward to the migrated account and
/// nothing else. A multi-account test must pass `accountId:` explicitly and call the real, scoped
/// method instead of these.
extension MailStore {
    func thread(id: String) async throws -> Thread? {
        try await thread(id: id, accountId: Account.migratedID)
    }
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
    func messageIDs(inThread threadID: String, withLabel labelID: String) async throws -> Set<String> {
        try await messageIDs(inThread: threadID, accountId: Account.migratedID, withLabel: labelID)
    }
    func unreadMessageIDs(inThread threadID: String) async throws -> Set<String> {
        try await unreadMessageIDs(inThread: threadID, accountId: Account.migratedID)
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
    func revertLabelChange(messageID: String, add: [String], remove: [String]) async throws {
        try await revertLabelChange(messageID: messageID, accountId: Account.migratedID, add: add, remove: remove)
    }
    @discardableResult
    func toggleLabel(messageID: String, labelID: String) async throws -> Bool {
        try await toggleLabel(messageID: messageID, accountId: Account.migratedID, labelID: labelID)
    }
    @discardableResult
    func toggleLabel(threadID: String, labelID: String,
                     turnOnScope: ThreadLabelScope = .allMessages,
                     showingTrash: Bool = false) async throws -> LabelToggle {
        try await toggleLabel(threadID: threadID, accountId: Account.migratedID, labelID: labelID,
                              turnOnScope: turnOnScope, showingTrash: showingTrash)
    }
    @discardableResult
    func starThread(_ threadID: String, showingTrash: Bool = false) async throws -> String? {
        try await starThread(threadID, accountId: Account.migratedID, showingTrash: showingTrash)
    }
    @discardableResult
    func recategorize(threadID: String, to category: MailCategory) async throws -> [MessageLabelDelta] {
        try await recategorize(threadID: threadID, accountId: Account.migratedID, to: category)
    }
    @discardableResult
    func recategorize(messageID: String, to category: MailCategory) async throws -> MessageLabelDelta {
        try await recategorize(messageID: messageID, accountId: Account.migratedID, to: category)
    }
    func archive(messageID: String) async throws {
        try await archive(messageID: messageID, accountId: Account.migratedID)
    }
    func setStarred(messageID: String, _ starred: Bool) async throws {
        try await setStarred(messageID: messageID, accountId: Account.migratedID, starred)
    }
    func setRead(messageID: String, _ read: Bool) async throws {
        try await setRead(messageID: messageID, accountId: Account.migratedID, read)
    }
    @discardableResult
    func trash(messageID: String) async throws -> MessageLabelDelta {
        try await trash(messageID: messageID, accountId: Account.migratedID)
    }
    @discardableResult
    func untrash(messageID: String) async throws -> Bool {
        try await untrash(messageID: messageID, accountId: Account.migratedID)
    }
    @discardableResult
    func trash(threadID: String) async throws -> [MessageLabelDelta] {
        try await trash(threadID: threadID, accountId: Account.migratedID)
    }
    @discardableResult
    func untrash(threadID: String) async throws -> [String] {
        try await untrash(threadID: threadID, accountId: Account.migratedID)
    }
    func deleteMessages(ids: [String]) async throws {
        try await deleteMessages(ids: ids, accountId: Account.migratedID)
    }
    func deleteDraft(id: String) async throws {
        try await deleteDraft(id: id, accountId: Account.migratedID)
    }
}

/// `MessageLabel(messageId:labelId:)` without an account: the same one-account shorthand, for a
/// fixture built directly from the struct rather than through a store method.
extension MessageLabel {
    init(messageId: String, labelId: String) {
        self.init(messageId: messageId, labelId: labelId, accountId: Account.migratedID)
    }
}

import Foundation
import GRDB

public struct PendingMutation: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "pending_mutation"
    public var id: String
    public var messageId: String
    /// Which account will flush this (GRE-205). It must equal the message's own account or the
    /// composite foreign key rejects the row — the rebuild dropped the schema-level default that used
    /// to hide a missing value, which is how this surfaced: every toggle silently enqueueing nothing.
    public var accountId: String
    public var addLabels: String      // comma-joined label ids
    public var removeLabels: String
    public var attempts: Int
    public var createdAt: Date
    public var lastAttemptAt: Date?   // when the last flush attempt failed; NULL = never tried (retry now)
    public var operation: String      // "modify" | "trash" | "untrash"
    /// Proof Farnsworth queued this change (`QueueSigner`). The store fills it on insert; a row
    /// without a valid one is never applied.
    public var mac: String?

    public var addLabelIDs: [String] { addLabels.isEmpty ? [] : addLabels.components(separatedBy: ",") }
    public var removeLabelIDs: [String] { removeLabels.isEmpty ? [] : removeLabels.components(separatedBy: ",") }

    public init(id: String, messageId: String, addLabelIDs: [String], removeLabelIDs: [String],
                operation: String = "modify", attempts: Int = 0, createdAt: Date = Date(),
                lastAttemptAt: Date? = nil, accountId: String = Account.migratedID) {
        self.accountId = accountId
        self.id = id; self.messageId = messageId
        self.addLabels = addLabelIDs.joined(separator: ",")
        self.removeLabels = removeLabelIDs.joined(separator: ",")
        self.operation = operation
        self.attempts = attempts; self.createdAt = createdAt; self.lastAttemptAt = lastAttemptAt
    }
}

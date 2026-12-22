import Foundation
import GRDB

public struct OutboxEntry: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "send_outbox"
    public var id: String
    /// Which account sends this (GRE-205). The `send_outbox` table has carried the column since the
    /// account migration; the record did not, so nothing could READ it — which is how `retry` came to
    /// resend another account's message through the migrated account's credentials.
    public var accountId: String
    public var draftId: String?
    public var threadId: String?
    public var toSummary: String
    public var subject: String
    public var status: String        // "queued" | "sending" | "failed"
    public var attempts: Int
    public var lastError: String?
    public var createdAt: Date
    public var lastAttemptAt: Date?  // when the last send attempt ran; drives auto-retry backoff
    /// The earliest moment this may be sent (GRE-200 Undo Send). Nil means immediately, which is both
    /// the default and what every row written before the column existed reads as.
    ///
    /// A hold is NOT a status. The row stays "queued" throughout, so a crash during the hold recovers
    /// exactly as any other queued row does, and the hold survives with it.
    public var sendAfter: Date?
    /// Proof Farnsworth wrote this row (`QueueSigner`). The store fills it on insert; a row without
    /// a valid one is never sent. Nil on a value built in memory until the store signs it.
    public var mac: String?

    public init(id: String, draftId: String?, threadId: String?, toSummary: String, subject: String,
                status: String, attempts: Int, lastError: String?, createdAt: Date, lastAttemptAt: Date? = nil,
                sendAfter: Date? = nil, accountId: String = Account.migratedID) {
        self.accountId = accountId
        self.id = id; self.draftId = draftId; self.threadId = threadId
        self.toSummary = toSummary; self.subject = subject
        self.status = status; self.attempts = attempts; self.lastError = lastError; self.createdAt = createdAt
        self.lastAttemptAt = lastAttemptAt
        self.sendAfter = sendAfter
    }
}

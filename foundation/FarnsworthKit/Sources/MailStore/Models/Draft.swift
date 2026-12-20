import Foundation
import GRDB

public struct Draft: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "draft"
    public var id: String
    public var messageId: String?
    /// Which account's mail this belongs to (GRE-205). Defaulted so every existing caller is
    /// unchanged while there is one account; the sync supplies it once there are two.
    public var accountId: String
    public var threadId: String?

    public init(id: String, messageId: String? = nil, threadId: String? = nil,
                accountId: String = Account.migratedID) {
        self.accountId = accountId
        self.id = id; self.messageId = messageId; self.threadId = threadId
    }
}

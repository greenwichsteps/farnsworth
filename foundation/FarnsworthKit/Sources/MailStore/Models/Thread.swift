import Foundation
import GRDB

public struct Thread: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "thread"
    public var id: String
    public var historyId: String?
    public var snippet: String?
    public var lastMessageDate: Date?
    /// Which account's mail this is (GRE-205). Defaulted so every existing caller and fixture is
    /// unchanged; a second account is the thing that has to say which one it means.
    public var accountId: String

    public init(id: String, historyId: String? = nil, snippet: String? = nil, lastMessageDate: Date? = nil,
                accountId: String = Account.migratedID) {
        self.id = id; self.historyId = historyId; self.snippet = snippet; self.lastMessageDate = lastMessageDate
        self.accountId = accountId
    }
}

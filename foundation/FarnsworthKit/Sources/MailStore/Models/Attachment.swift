import Foundation
import GRDB

public struct Attachment: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "attachment"
    public var id: String
    public var messageId: String
    /// Which account's mail this belongs to (GRE-205). Defaulted so every existing caller is
    /// unchanged while there is one account; the sync supplies it once there are two.
    public var accountId: String
    public var filename: String?
    public var mimeType: String?
    public var size: Int?
    public var filePath: String?
    public var downloadedAt: Date?

    public init(id: String, messageId: String, filename: String? = nil, mimeType: String? = nil,
                size: Int? = nil, filePath: String? = nil, downloadedAt: Date? = nil,
                accountId: String = Account.migratedID) {
        self.accountId = accountId
        self.id = id; self.messageId = messageId; self.filename = filename; self.mimeType = mimeType
        self.size = size; self.filePath = filePath; self.downloadedAt = downloadedAt
    }
}

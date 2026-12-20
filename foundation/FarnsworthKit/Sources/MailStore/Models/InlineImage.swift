import Foundation
import GRDB

/// An embedded `cid:` image saved at body-fetch time (GRE-188 §5.2). The bytes live in the file at
/// `filePath`, not in SQLite; the row says which file holds which Content-ID of which message.
public struct InlineImage: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "inline_image"
    public var messageId: String
    /// Which account's mail this belongs to (GRE-205). Defaulted so every existing caller is
    /// unchanged while there is one account; the sync supplies it once there are two.
    public var accountId: String
    /// Brackets already stripped, so it equals the id in the body's `cid:` URL.
    public var contentId: String
    public var mimeType: String
    public var filePath: String

    public init(messageId: String, contentId: String, mimeType: String, filePath: String,
                accountId: String = Account.migratedID) {
        self.accountId = accountId
        self.messageId = messageId; self.contentId = contentId; self.mimeType = mimeType; self.filePath = filePath
    }

    public var fileURL: URL { URL(fileURLWithPath: filePath) }
}

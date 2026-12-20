import Foundation
import GRDB

public struct MessageLabel: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "message_label"
    public var messageId: String
    public var labelId: String
    /// Which account's mail this belongs to (GRE-205).
    ///
    /// **`upsertMessageLabels` keys its write on exactly this field (GRE-205 Task 2)**, so a caller
    /// building one MUST name the message's own account: **no default** (GRE-205 Task 8), so a caller
    /// cannot forget it and have a record silently claim the migrated account. Before the default was
    /// removed, a record left with it silently claimed the migrated account, and
    /// `link(_:to:accountId:in:)` then wrote nothing when that did not match the message's real one
    /// (see `AccountTests`'s `testALabelAssociationTakesItsAccountFromTheRow`).
    public var accountId: String

    public init(messageId: String, labelId: String, accountId: String) {
        self.accountId = accountId
        self.messageId = messageId; self.labelId = labelId
    }
}

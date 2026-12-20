import Foundation
import GRDB

/// One address of one person from a Google contact source (GRE-381). A person with three emails is
/// three rows. Composite key: read and delete with filters, never `fetchOne(db, key:)`.
public struct ContactRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "contact"
    public var accountId: String
    /// `PeopleSource` raw value.
    public var source: String
    public var resourceName: String
    /// Lowercased.
    public var address: String
    public var name: String?
    public var photoURL: String?

    public init(accountId: String, source: String, resourceName: String, address: String,
                name: String? = nil, photoURL: String? = nil) {
        self.accountId = accountId; self.source = source; self.resourceName = resourceName
        self.address = address; self.name = name; self.photoURL = photoURL
    }
}

/// Where one (account, source) incremental sync stands.
public struct ContactSyncState: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "contact_sync"
    public var accountId: String
    public var source: String
    public var syncToken: String?
    public var refreshedAt: Date?

    public init(accountId: String, source: String, syncToken: String? = nil, refreshedAt: Date? = nil) {
        self.accountId = accountId; self.source = source
        self.syncToken = syncToken; self.refreshedAt = refreshedAt
    }
}

/// What a source said about one person. MailStore cannot see GmailAPI's `PersonEntry`, so the caller
/// maps it into this.
public struct ContactPerson: Equatable, Sendable {
    public let resourceName: String
    public let name: String?
    public let emails: [String]
    public let photoURL: String?
    public let deleted: Bool

    public init(resourceName: String, name: String?, emails: [String], photoURL: String?, deleted: Bool) {
        self.resourceName = resourceName; self.name = name; self.emails = emails
        self.photoURL = photoURL; self.deleted = deleted
    }
}

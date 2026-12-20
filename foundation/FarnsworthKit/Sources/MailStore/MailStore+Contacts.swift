import Foundation
import GRDB

extension MailStore {
    /// Full read: replace every row of (accountId, source) with `people`; incremental: upsert changed people
    /// and delete `deleted` ones (by resourceName). Then store `syncToken` and `refreshedAt`. One transaction.
    ///
    /// Re-reads the account INSIDE the transaction: if it is gone or Contacts is no longer usable (switched
    /// off, grant lost) nothing is written and the result is false. A check made before the call would be
    /// undone by a switch-off landing in between, and a removed account would fail its foreign key.
    @discardableResult
    public func applyContacts(accountId: String, source: String, people: [ContactPerson],
                              full: Bool, syncToken: String?, at: Date) async throws -> Bool {
        try await dbWriter.write { db in
            guard let account = try Account.fetchOne(db, key: accountId),
                  AccountServices.isUsable(.contacts, account: account) else { return false }
            if full {
                try ContactRecord.filter(Column("accountId") == accountId && Column("source") == source)
                    .deleteAll(db)
            }
            for person in people {
                // A changed email list replaces the person's old rows.
                try ContactRecord.filter(Column("accountId") == accountId && Column("source") == source
                                         && Column("resourceName") == person.resourceName).deleteAll(db)
                if person.deleted { continue }
                for email in person.emails {
                    let address = email.lowercased()
                    try ContactRecord(accountId: accountId, source: source, resourceName: person.resourceName,
                                      address: address, name: person.name, photoURL: person.photoURL)
                        .save(db)
                }
            }
            try ContactSyncState(accountId: accountId, source: source, syncToken: syncToken, refreshedAt: at)
                .save(db)
            return true
        }
    }

    public func contactSyncState(accountId: String, source: String) async throws -> ContactSyncState? {
        try await dbWriter.read { db in
            try ContactSyncState.filter(Column("accountId") == accountId && Column("source") == source)
                .fetchOne(db)
        }
    }

    /// When the account's contacts were last refreshed: the OLDEST of its sources' stamps, so one
    /// stale source makes the account due. Nil when no source has been stamped.
    public func contactsRefreshedAt(accountId: String) async throws -> Date? {
        try await dbWriter.read { db in
            try ContactSyncState.filter(Column("accountId") == accountId).fetchAll(db)
                .compactMap(\.refreshedAt).min()
        }
    }

    public func contacts(accountIds: Set<String>) async throws -> [ContactRecord] {
        try await dbWriter.read { db in
            try ContactRecord.filter(accountIds.contains(Column("accountId")))
                .order(Column("accountId"), Column("source"), Column("resourceName"), Column("address"))
                .fetchAll(db)
        }
    }

    public func deleteContacts(accountId: String) async throws {
        try await dbWriter.write { db in try Self.deleteContacts(db, accountId: accountId) }
    }

    /// The same delete inside a caller's transaction (switching Contacts off).
    static func deleteContacts(_ db: Database, accountId: String) throws {
        try ContactRecord.filter(Column("accountId") == accountId).deleteAll(db)
        try ContactSyncState.filter(Column("accountId") == accountId).deleteAll(db)
    }
}

import Foundation
import GRDB

/// One address compose can suggest, with how much this account has had to do with it.
public struct AddressBookEntry: Sendable, Equatable {
    public let email: String
    /// The display name last seen with this address, if any.
    public let name: String?
    /// Messages this account SENT with the address in To, Cc or Bcc, among the ones read.
    public let sentCount: Int
    /// Messages this account RECEIVED from the address, among the ones read.
    public let receivedCount: Int
    /// The newest of those messages.
    public let lastSeen: Date?

    public init(email: String, name: String?, sentCount: Int, receivedCount: Int, lastSeen: Date?) {
        self.email = email; self.name = name
        self.sentCount = sentCount; self.receivedCount = receivedCount; self.lastSeen = lastSeen
    }
}

/// Recipient autocomplete's source (founder, 2026-09-29, parity with other Mac mail apps): the addresses already in
/// this account's mail. No new Google permission: Contacts would need one, and with it more
/// verification (GRE-381).
///
/// Read fresh per compose window rather than stored: a table of its own would be a migration of the
/// only copy of the founder's mail for something two bounded reads answer in milliseconds.
extension MailStore {
    /// The account's newest SENT messages, read from `message_label_on_labelId` (accountId, labelId)
    /// and joined to `message` in that order (CROSS JOIN); only those rows are sorted.
    ///
    /// `INDEXED BY` because the planner, with no `sqlite_stat1`, picks the primary key (accountId,
    /// messageId, labelId) instead, which is constrained on `accountId` alone and so walks EVERY label
    /// row the account has to find its SENT ones (`AddressBookTests` plans it).
    static let sentRecipientsSQL = """
        SELECT m.toRecipients, m.cc, m.bcc, m.internalDate
        FROM message_label ml INDEXED BY message_label_on_labelId CROSS JOIN message m ON m.accountId = ml.accountId AND m.id = ml.messageId
        WHERE ml.accountId = ? AND ml.labelId = 'SENT'
        ORDER BY m.internalDate DESC
        LIMIT ?
        """

    /// The account's newest RECEIVED messages: the date index walked newest first, stopping at the
    /// limit. For an account that holds a large share of the store; see `receivedSendersSmallSQL`. `+accountId` keeps the account filter from driving the plan (the 2026-09-29 Inbox lesson:
    /// pushed into the index it walks every message of the account and sorts them). Spam and your own
    /// sent mail and drafts are not people you correspond with.
    static let receivedSendersSQL = """
        SELECT m.sender, m.internalDate
        FROM message m INDEXED BY message_on_internalDate
        WHERE +m.accountId = ? AND m.sender IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM message_label ml
                          WHERE ml.accountId = m.accountId AND ml.messageId = m.id
                            AND ml.labelId IN ('SENT', 'DRAFT', 'SPAM'))
        ORDER BY m.internalDate DESC, m.id DESC
        LIMIT ?
        """

    /// The same rows for a SMALL account, read through `message_on_accountId` and sorted (review,
    /// 2026-09-30). The date index has no account column, so the walk above stops only once it has
    /// met `limit` of THIS account's messages: for the founder's second mailbox (hundreds of messages
    /// beside the first one's 134k) that is every entry of the whole index, on every compose.
    /// Reading the account's own rows and sorting them costs what the account holds, which for a
    /// small one is little. Which to use is decided by the account's size (`addressBook`).
    static let receivedSendersSmallSQL = """
        SELECT m.sender, m.internalDate
        FROM message m INDEXED BY message_on_accountId
        WHERE m.accountId = ? AND m.sender IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM message_label ml
                          WHERE ml.accountId = m.accountId AND ml.messageId = m.id
                            AND ml.labelId IN ('SENT', 'DRAFT', 'SPAM'))
        ORDER BY m.internalDate DESC, m.id DESC
        LIMIT ?
        """

    /// Every address this account has written to or heard from recently, merged by address (any case).
    /// `excluding` is the account's own addresses: you never suggest yourself.
    ///
    /// Bounded: the newest `sentLimit` sent messages and the newest `receivedLimit` received ones.
    /// The received read takes one of two plans by the account's size (`smallAccount` messages or
    /// fewer reads the account's own rows); the one case left that walks far is a LARGE account whose
    /// mail is all older than another account's, recorded rather than handled.
    public func addressBook(accountId: String, excluding own: Set<String> = [],
                            sentLimit: Int = 2000, receivedLimit: Int = 3000,
                            smallAccount: Int = 20_000) async throws -> [AddressBookEntry] {
        let mine = Set(own.map { $0.lowercased() })
        return try await dbWriter.read { db in
            var book: [String: (email: String, name: String?, nameDate: Date?, sent: Int, received: Int, last: Date?)] = [:]
            func note(_ address: EmailAddress, date: Date?, sent: Bool) {
                let key = address.email.lowercased()
                guard key.contains("@"), !mine.contains(key) else { return }
                var entry = book[key] ?? (address.email, nil, nil, 0, 0, nil)
                if sent { entry.sent += 1 } else { entry.received += 1 }
                // The NEWEST name wins, across both reads: all the sent rows come first, so "first
                // seen" would let a years-old sent header outrank how the person signs their mail now.
                if let name = address.name, !name.isEmpty,
                   entry.name == nil || (date ?? .distantPast) > (entry.nameDate ?? .distantPast) {
                    entry.name = name
                    entry.nameDate = date
                }
                if entry.last == nil || (date ?? .distantPast) > (entry.last ?? .distantPast) { entry.last = date }
                book[key] = entry
            }
            for row in try Row.fetchAll(db, sql: Self.sentRecipientsSQL, arguments: [accountId, sentLimit]) {
                let date: Date? = row["internalDate"]
                // One message counts once per address, however many of To, Cc and Bcc name it.
                var seen = Set<String>()
                for header in [row["toRecipients"], row["cc"], row["bcc"]] as [String?] {
                    for address in AddressParser.parse(header ?? "") where seen.insert(address.email.lowercased()).inserted {
                        note(address, date: date, sent: true)
                    }
                }
            }
            let size = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE accountId = ?",
                                        arguments: [accountId]) ?? 0
            let received = size <= smallAccount ? Self.receivedSendersSmallSQL : Self.receivedSendersSQL
            for row in try Row.fetchAll(db, sql: received, arguments: [accountId, receivedLimit]) {
                guard let sender: String = row["sender"], let address = AddressParser.parse(sender).first else { continue }
                note(address, date: row["internalDate"], sent: false)
            }
            return book.values.map {
                AddressBookEntry(email: $0.email, name: $0.name, sentCount: $0.sent,
                                 receivedCount: $0.received, lastSeen: $0.last)
            }
        }
    }
}

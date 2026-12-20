@testable import FarnsworthUI
import MailStore

/// Test-only spellings for the one-account fixtures that predate account-scoped targets. Production code
/// has no such shorthand on purpose: there, the account always comes from the row. New multi-account
/// tests must use `thread(account:id:)` / `message(account:id:)` explicitly.
extension MailTarget {
    static func thread(_ id: String) -> MailTarget { .thread(account: Account.migratedID, id: id) }
    static func message(_ id: String) -> MailTarget { .message(account: Account.migratedID, id: id) }
}

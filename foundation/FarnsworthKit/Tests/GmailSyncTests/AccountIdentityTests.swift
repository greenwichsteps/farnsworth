import XCTest
import GmailAPI
import MailStore

/// One fact, two modules (GRE-205).
///
/// `GmailAPI` depends on nothing on purpose, so `GoogleOAuth` cannot reference `Account.migratedID`
/// and spells the same id again. That is a copy, and a copy drifts. This test is the only thing
/// joining them: if the store ever renames the account its migration creates, a `GoogleOAuth` built
/// with no arguments would go looking for a different account's token, and nothing else would notice.
///
/// It lives here because this is the lowest target that can see both modules.
final class AccountIdentityTests: XCTestCase {
    func testTheDefaultOAuthAccountIsTheAccountTheStoreMigratesInto() {
        XCTAssertEqual(GoogleOAuth.defaultAccountID, Account.migratedID)
    }
}

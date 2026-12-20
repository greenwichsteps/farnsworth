import XCTest
@testable import FarnsworthUI
import MailStore

/// The sidebar's outer scope (GRE-205). Two pure functions carry the whole rule, so they are tested
/// without a store, a coordinator or a view.
final class MailboxScopeTests: XCTestCase {
    private let known = [
        Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0),
        Account(id: "second", email: "work@example.com", sortIndex: 1),
    ]

    func testAllMeansEveryAccountTheStoreKnows() {
        XCTAssertEqual(MailboxScope.accountIDs(for: .all, known: known), [Account.migratedID, "second"])
    }

    func testOneAccountMeansExactlyThatAccount() {
        XCTAssertEqual(MailboxScope.accountIDs(for: .account("second"), known: known), ["second"])
    }

    /// The failure this guards is a stale UserDefaults value: an account removed between launches
    /// must not leave the app scoped to a mailbox that no longer exists, showing nothing for ever.
    func testAScopeNamingAnAccountThatIsGoneFallsBackToAll() {
        XCTAssertEqual(MailboxScope.resolve(.account("deleted"), against: known), .all)
        XCTAssertEqual(MailboxScope.accountIDs(for: .account("deleted"), known: known), [])
    }

    func testAScopeNamingAKnownAccountIsKept() {
        XCTAssertEqual(MailboxScope.resolve(.account("second"), against: known), .account("second"))
    }

    func testAllIsAlwaysValidEvenWithNoAccounts() {
        XCTAssertEqual(MailboxScope.resolve(.all, against: []), .all)
        XCTAssertEqual(MailboxScope.accountIDs(for: .all, known: []), [])
    }

    func testItRoundTripsThroughItsStoredForm() {
        for scope in [MailboxScope.all, .account("second"), .account("a:b:c")] {
            XCTAssertEqual(MailboxScope(storedValue: scope.storedValue), scope)
        }
    }

    func testAnUnreadableStoredValueIsNotADefaultedAccount() {
        // A corrupt or truncated value must read as "no opinion", never as `.account("")`, which
        // would scope the whole app to an account id that can never exist.
        XCTAssertNil(MailboxScope(storedValue: "account:"))
        XCTAssertNil(MailboxScope(storedValue: "nonsense"))
        XCTAssertNil(MailboxScope(storedValue: ""))
    }
}

extension MailboxScopeTests {
    /// With one account there is nothing to choose between, and drawing a picker over a single row is
    /// the same mistake as drawing profile TABS for a single profile.
    func testThePickerIsNotDrawnForOneAccount() {
        XCTAssertFalse(ScopePicker.isDrawn(known: [Account(id: Account.migratedID, email: "a@x.com")]))
        XCTAssertFalse(ScopePicker.isDrawn(known: []))
        XCTAssertTrue(ScopePicker.isDrawn(known: known))
    }

    func testItNamesAccountsByAddress() {
        XCTAssertEqual(ScopePicker.title(for: .all, known: known), "All Accounts")
        XCTAssertEqual(ScopePicker.title(for: .account("second"), known: known), "work@example.com")
    }

    /// GRE-384: a nickname, when set, is how the picker names the account.
    func testThePickerNamesAnAccountByItsNickname() {
        var work = Account(id: "second", email: "work@example.com", sortIndex: 1)
        work.nickname = "Work"
        XCTAssertEqual(ScopePicker.title(for: .account("second"), known: [known[0], work]), "Work")
    }

    /// An account whose first sync has not resolved its address yet still has to be selectable, and
    /// showing an empty row would read as a rendering bug.
    func testAnAccountWithNoAddressYetIsStillNamed() {
        let pending = [Account(id: "fresh", email: nil, sortIndex: 1)]
        XCTAssertEqual(ScopePicker.title(for: .account("fresh"), known: pending), "fresh")
    }

    func testAScopeNamingAMissingAccountTitlesAsAllRatherThanBlank() {
        XCTAssertEqual(ScopePicker.title(for: .account("gone"), known: known), "All Accounts")
    }

    // Go > accounts (founder, 2026-12-04): the picker became the sidebar's first row and scrolls away,
    // so the menu bar switches accounts too.
    func testGoMenuAccountsAreAllThenEachAccountInOrderWithControlCommandDigits() {
        let known = (1...3).map { Account(id: "a\($0)", email: "a\($0)@x.com", sortIndex: $0) }
        let entries = ScopePicker.goMenuEntries(known: known, pause: .none)
        XCTAssertEqual(entries.map(\.scope), [.all, .account("a1"), .account("a2"), .account("a3")])
        XCTAssertEqual(entries.map(\.title), ["All Accounts", "a1@x.com", "a2@x.com", "a3@x.com"])
        XCTAssertEqual(entries.map(\.digit), [0, 1, 2, 3])
    }

    func testGoMenuAccountsPastNineHaveNoDigitAndOneAccountHasNoEntries() {
        let many = (1...11).map { Account(id: "a\($0)", email: "a\($0)@x.com", sortIndex: $0) }
        let digits = ScopePicker.goMenuEntries(known: many, pause: .none).map(\.digit)
        XCTAssertEqual(digits, [0] + Array(1...9) + [nil, nil])
        XCTAssertTrue(ScopePicker.goMenuEntries(known: [many[0]], pause: .none).isEmpty,
                      "nothing to switch between, as the picker is not drawn")
    }
}

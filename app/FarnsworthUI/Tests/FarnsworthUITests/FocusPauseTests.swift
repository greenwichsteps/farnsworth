import XCTest
@testable import FarnsworthUI
import MailStore

/// Which accounts a Focus has paused (GRE-635), tested as pure rules.
final class FocusPauseTests: XCTestCase {
    private let known = [
        Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0),
        Account(id: "second", email: "work@example.com", sortIndex: 1),
    ]

    private func pause(_ ids: Set<String>, overridden: Set<String> = [], anyway: Bool = false) -> FocusPause {
        FocusPause(paused: ids, overridden: overridden, showingAnyway: anyway)
    }

    func testAPausedAccountIsLeftOutOfAllAccounts() {
        let p = pause(["second"])
        XCTAssertEqual(MailboxScope.accountIDs(for: .all, known: known, pause: p), [Account.migratedID])
        XCTAssertTrue(p.hides("second"))
        XCTAssertFalse(p.hides(Account.migratedID))
    }

    func testAnOverriddenAccountIsShownWhenChosenButNotInAll() {
        let p = pause(["second"], overridden: ["second"])
        XCTAssertEqual(MailboxScope.effective(.account("second"), known: known, pause: p), .account("second"))
        XCTAssertEqual(MailboxScope.accountIDs(for: .all, known: known, pause: p), [Account.migratedID])
        XCTAssertFalse(p.hides("second"))
    }

    func testShowAnywayBringsEveryAccountBack() {
        let p = pause(["second", Account.migratedID], anyway: true)
        XCTAssertEqual(MailboxScope.accountIDs(for: .all, known: known, pause: p), [Account.migratedID, "second"])
        XCTAssertEqual(MailboxScope.effective(.account("second"), known: known, pause: p), .account("second"))
        XCTAssertFalse(p.hides("second"))
    }

    func testAChosenPausedAccountShowsAllAccounts() {
        XCTAssertEqual(MailboxScope.effective(.account("second"), known: known, pause: pause(["second"])), .all)
    }

    func testAnUnpausedAccountKeepsItsScope() {
        XCTAssertEqual(MailboxScope.effective(.account("second"), known: known, pause: pause([Account.migratedID])),
                       .account("second"))
        XCTAssertEqual(MailboxScope.accountIDs(for: .account("second"), known: known, pause: pause([])), ["second"])
    }

    func testOverridesStillSilence() {
        let p = pause(["second"], overridden: ["second"])
        XCTAssertTrue(p.silences("second"))
        XCTAssertFalse(p.silences(Account.migratedID))
        XCTAssertTrue(pause(["second"], anyway: true).silences("second"))
    }

    func testARemovedAccountIdIsIgnored() {
        let p = pause(["gone"])
        XCTAssertEqual(MailboxScope.accountIDs(for: .all, known: known, pause: p), [Account.migratedID, "second"])
        XCTAssertEqual(MailboxScope.effective(.account("second"), known: known, pause: p), .account("second"))
        XCTAssertEqual(MailboxScope.effective(.account("gone"), known: known, pause: p), .all)
    }

    func testANewFocusListClearsOverrides() {
        let p = pause(["second"], overridden: ["second"], anyway: true).starting(paused: [Account.migratedID])
        XCTAssertEqual(p, pause([Account.migratedID]))
    }

    func testTheSameListKeepsOverrides() {
        let p = pause(["second"], overridden: ["second"], anyway: true)
        XCTAssertEqual(p.starting(paused: ["second"]), p)
    }

    func testEveryAccountPaused() {
        XCTAssertTrue(pause([Account.migratedID, "second"]).everyAccountPaused(known: known))
        XCTAssertFalse(pause(["second"]).everyAccountPaused(known: known))
        XCTAssertFalse(pause(["second"]).everyAccountPaused(known: []))
    }

    func testItRoundTripsThroughDefaults() {
        let defaults = FocusPauseDefaults.transient()
        XCTAssertEqual(defaults.load(), .none)
        let p = pause(["second"], overridden: ["second"], anyway: true)
        defaults.save(p)
        XCTAssertEqual(defaults.load(), p)
    }

    func testUnreadableDefaultsMeanNothingPaused() {
        let defaults = FocusPauseDefaults(read: { Data("not json".utf8) }, write: { _ in })
        XCTAssertEqual(defaults.load(), .none)
    }
}

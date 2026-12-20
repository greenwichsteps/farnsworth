import XCTest
@testable import FarnsworthUI
import MailStore

/// What the "Move to" control offers, and the filter over it (GRE-392, GRE-390).
final class MoveDestinationsTests: XCTestCase {
    private let labels = [UserLabel(account: Account.migratedID, labelID: "WORK", name: "Client Work"),
                          UserLabel(account: Account.migratedID, labelID: "PERS", name: "Personal"),
                          UserLabel(account: Account.migratedID, labelID: "MERC", name: "Mercury")]

    private func sections(viewing: SidebarItem?, canMoveToInbox: Bool = true,
                          spam: SpamAction = .report)
    -> (labels: [MoveDestination], mailboxes: [MoveDestination]) {
        MoveDestinations.sections(labels: labels, viewing: viewing,
                                  canMoveToInbox: canMoveToInbox, spam: spam)
    }

    /// The nit from GRE-392, and it stopped being a nit once `moveTo` started stripping the source:
    /// "move Mercury to Mercury" would remove and re-add one label in a single modify.
    func testTheLabelYouAreLookingAtIsNotOffered() {
        let s = sections(viewing: .userLabel(UserLabel(account: Account.migratedID, labelID: "MERC", name: "Mercury")))
        XCTAssertEqual(s.labels.map(\.name), ["Client Work", "Personal"])
    }

    func testFromASystemMailboxEveryLabelIsOffered() {
        for item in [SidebarItem.systemLabel(id: "INBOX", name: "Inbox"), .allMail,
                     .category(.promotions)] {
            XCTAssertEqual(sections(viewing: item).labels.count, 3, "\(item) dropped a label")
        }
    }

    /// Inbox appears only when the row is not already there, which is the same pair `canArchive` and
    /// `canMoveToInbox` are: offering both would let the user "move" a thread where it already is.
    func testInboxIsOfferedOnlyWhenTheRowIsNotAlreadyThere() {
        XCTAssertTrue(sections(viewing: .allMail, canMoveToInbox: true)
            .mailboxes.contains { $0.action == .inbox })
        XCTAssertFalse(sections(viewing: .systemLabel(id: "INBOX", name: "Inbox"), canMoveToInbox: false)
            .mailboxes.contains { $0.action == .inbox })
    }

    /// The spam entry carries the caption AND the direction it was built from, so a menu left open
    /// across a background sync cannot say one thing and do the other (the GRE-440 lesson).
    func testTheSpamEntryCarriesItsOwnDirection() {
        let report = sections(viewing: .allMail, spam: .report).mailboxes.last
        XCTAssertEqual(report?.name, SpamAction.report.label.title)
        XCTAssertEqual(report?.action, .spam(.report))
        let not = sections(viewing: .allMail, spam: .notSpam).mailboxes.last
        XCTAssertEqual(not?.name, SpamAction.notSpam.label.title)
        XCTAssertEqual(not?.action, .spam(.notSpam))
    }

    /// The toolbar offered Report Spam and the menu bar did not. Both read this list now, so the only
    /// way they can differ again is if one of them stops reading it.
    /// A destination list takes nouns: "Trash" inside a control called "Move to", not the shared
    /// "Move to Trash" caption the ACTION surfaces use. Fails if someone reunifies the two by name.
    func testTheTrashEntryIsNamedAsADestination() {
        let m = sections(viewing: nil).mailboxes
        XCTAssertEqual(m.first { $0.action == .trash }?.name, "Trash")
    }

    func testTrashAndSpamAreAlwaysOffered() {
        let m = sections(viewing: .userLabel(UserLabel(account: Account.migratedID, labelID: "MERC", name: "Mercury")), canMoveToInbox: false).mailboxes
        XCTAssertTrue(m.contains { $0.action == .trash })
        XCTAssertTrue(m.contains { if case .spam = $0.action { return true }; return false })
    }

    // MARK: the filter (GRE-390)

    /// A SUBSTRING match, not a prefix: "work" has to find "Client Work", which is the case that makes
    /// the field worth having at all.
    func testTheFilterMatchesInsideAName() {
        let all = sections(viewing: nil).labels
        XCTAssertEqual(MoveDestinations.matching(all, query: "work").map(\.name), ["Client Work"])
    }

    func testTheFilterIgnoresCaseAndDiacritics() {
        let ds = [MoveDestination(name: "Café", icon: "tag", action: .label(UserLabel(account: Account.migratedID, labelID: "C", name: "L")))]
        XCTAssertEqual(MoveDestinations.matching(ds, query: "CAFE").count, 1)
    }

    func testAnEmptyOrBlankQueryOffersEverything() {
        let all = sections(viewing: nil).labels
        XCTAssertEqual(MoveDestinations.matching(all, query: "").count, all.count)
        XCTAssertEqual(MoveDestinations.matching(all, query: "   ").count, all.count)
    }

    func testNoMatchIsEmptyRatherThanEverything() {
        let all = sections(viewing: nil).labels
        XCTAssertTrue(MoveDestinations.matching(all, query: "zzz").isEmpty)
    }
}

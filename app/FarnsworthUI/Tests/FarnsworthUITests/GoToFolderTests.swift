import XCTest
import MailStore
@testable import FarnsworthUI

/// Go > Go to Folder… filtering. The sheet around it is placement only; this is where the decisions are.
final class GoToFolderTests: XCTestCase {
    private let sections = [
        SidebarModel.Section(id: "system", title: "Mailboxes", items: [
            .systemLabel(id: "INBOX", name: "Inbox"),
            .systemLabel(id: "STARRED", name: "Starred"),
            .allMail,
        ]),
        SidebarModel.Section(id: "categories", title: "Categories", items: [
            .category(.promotions),
        ]),
        SidebarModel.Section(id: "labels", title: "Labels", items: [
            .userLabel(UserLabel(account: Account.migratedID, labelID: "L1", name: "Mercury")),
            .userLabel(UserLabel(account: Account.migratedID, labelID: "L2", name: "Café")),
        ]),
    ]

    private func names(_ q: String) -> [String] {
        GoToFolder.matches(q, in: sections).map(\.displayName)
    }

    func testAnEmptyQueryOffersEverythingInSidebarOrder() {
        // Opening the sheet must show the full list, not nothing — and in sidebar order, which runs
        // Mailboxes, Categories, Labels, i.e. decreasing familiarity.
        XCTAssertEqual(names(""), ["Inbox", "Starred", "All Mail", "Promotions", "Mercury", "Café"])
    }

    func testAWhitespaceQueryIsStillEmpty() {
        // A stray space must not empty the list; `isEmpty` alone would not catch this.
        XCTAssertEqual(names("   ").count, 6)
    }

    func testMatchingIsCaseInsensitive() {
        XCTAssertEqual(names("inbox"), ["Inbox"])
        XCTAssertEqual(names("INBOX"), ["Inbox"])
    }

    func testMatchingIsASubstringNotAPrefix() {
        // "cur" is inside Mercury. Prefix-only matching is the obvious implementation and the wrong
        // one for a jump box: label names often share a leading word.
        XCTAssertEqual(names("cur"), ["Mercury"])
    }

    func testMatchingIgnoresDiacritics() {
        // Typing "cafe" must find "Café" — otherwise an accented label is unreachable from the
        // keyboard, which is the one thing this sheet exists to fix.
        XCTAssertEqual(names("cafe"), ["Café"])
    }

    func testACategoryIsReachableByItsOwnDisplayName() {
        // Categories carry no id-based name, so this also pins that `displayName` is what is searched.
        XCTAssertEqual(names("promo"), ["Promotions"])
    }

    func testNoMatchReturnsNothingRatherThanEverything() {
        XCTAssertTrue(names("zzz").isEmpty)
    }

    func testResultsSpanSectionsWhenTheQueryMatchesAcross() {
        // "a" appears in Starred, All Mail and Café; the flattening must not stop at the first section.
        XCTAssertEqual(names("a"), ["Starred", "All Mail", "Café"])
    }
}

/// Grouping. The headers carry real information — "Starred" the mailbox and a label called
/// "Starred receipts" are different things — which is why results are not a flat list.
final class GoToFolderGroupingTests: XCTestCase {
    private let sections = [
        SidebarModel.Section(id: "system", title: "Mailboxes", items: [
            .systemLabel(id: "INBOX", name: "Inbox"),
            .systemLabel(id: "STARRED", name: "Starred"),
        ]),
        SidebarModel.Section(id: "categories", title: "Categories", items: [
            .category(.social),
        ]),
        SidebarModel.Section(id: "labels", title: "Labels", items: [
            .userLabel(UserLabel(account: Account.migratedID, labelID: "L1", name: "Starred receipts")),
        ]),
    ]

    func testKeepsTheSidebarsGroupingAndOrder() {
        let g = GoToFolder.grouped("", in: sections)
        XCTAssertEqual(g.map(\.title), ["Mailboxes", "Categories", "Labels"])
        XCTAssertEqual(g.first?.items.count, 2)
    }

    func testDropsSectionsWithNoMatchRatherThanShowingAnEmptyHeader() {
        // "starred" hits a mailbox and a user label but nothing in Categories, which must not appear
        // as a bare heading.
        let g = GoToFolder.grouped("starred", in: sections)
        XCTAssertEqual(g.map(\.title), ["Mailboxes", "Labels"])
        XCTAssertEqual(g.flatMap(\.items).map(\.displayName), ["Starred", "Starred receipts"])
    }

    func testEveryGroupIsNonEmpty() {
        // The invariant the view relies on: it renders a header per group unconditionally.
        for q in ["", "s", "starred", "inbox"] {
            for group in GoToFolder.grouped(q, in: sections) {
                XCTAssertFalse(group.items.isEmpty, "empty group for query '\(q)'")
            }
        }
    }

    func testTheFlatOrderMatchesTheGroupedOrder() {
        // `matches` drives keyboard movement while `grouped` drives what is drawn; if they disagreed,
        // the arrows would walk in a different order than the eye reads.
        let q = "s"
        XCTAssertEqual(GoToFolder.matches(q, in: sections),
                       GoToFolder.grouped(q, in: sections).flatMap(\.items))
    }
}

/// What happens to the highlight when the results change under it (GRE-440 M4, GRE-445).
final class GoToFolderSelectionTests: XCTestCase {
    private let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")
    private let starred = SidebarItem.systemLabel(id: "STARRED", name: "Starred")
    private let work = SidebarItem.userLabel(UserLabel(account: Account.migratedID, labelID: "L1", name: "Work"))

    /// The results move for reasons other than typing: the 15s background sidebar reload adds and
    /// removes the Outbox row on its own. Resetting on every change would yank a highlight the user
    /// had arrowed to (GRE-440 M4).
    func testAStillValidSelectionIsKept() {
        let change = GoToFolder.selection(after: [inbox, starred, work], selected: starred)
        XCTAssertEqual(change, .keepAndReveal(starred))
    }

    /// And keeping it is not enough: the list around it changed shape, so it may now be below the
    /// fold. Nothing else scrolls, because `selected` itself did not change (GRE-445).
    func testAKeptSelectionIsAlsoRevealed() {
        guard case .keepAndReveal = GoToFolder.selection(after: [inbox, work], selected: work) else {
            return XCTFail("a kept selection was not revealed, so it can sit out of view")
        }
    }

    /// Typing past what it matched: Enter must not navigate to a mailbox that is no longer listed.
    func testASelectionThatFellOutOfTheResultsIsReplacedByTheFirst() {
        let change = GoToFolder.selection(after: [inbox, work], selected: starred)
        XCTAssertEqual(change, .reset(to: inbox))
    }

    func testNoResultsLeavesNothingSelected() {
        XCTAssertEqual(GoToFolder.selection(after: [], selected: starred), .reset(to: nil))
    }

    func testNothingSelectedTakesTheFirst() {
        XCTAssertEqual(GoToFolder.selection(after: [inbox, work], selected: nil), .reset(to: inbox))
    }
}

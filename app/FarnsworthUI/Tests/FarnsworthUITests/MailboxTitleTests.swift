import XCTest
import MailStore
@testable import FarnsworthUI

/// The toolbar's title slot (GRE-432). Pure, so the one part of a toolbar restructure that CAN be
/// tested is — the rest is declarative SwiftUI placement that only a screenshot can judge.
///
/// It doubles as the home for search state (GRE-436): the same slot that says "24 conversations" says
/// "37 results", and is the only place the 200-result cap can be admitted to the user.
final class MailboxTitleTests: XCTestCase {
    private let cap = 200

    func testNamesTheMailboxAndCountsIt() {
        let t = MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"),
                                rowCount: 24, isSearching: false, truncatedAt: nil, mode: .conversations)
        XCTAssertEqual(t.name, "Inbox")
        XCTAssertEqual(t.detail, "24 conversations")
    }

    /// The list is paged (2026-09-28): a full page is a floor, and saying "300 conversations" over a
    /// Spam of thousands would be a lie by omission.
    func testAPagedListSaysItsCountIsAFloor() {
        let paged = MailboxTitle.of(selection: .systemLabel(id: "SPAM", name: "Spam"), rowCount: 300,
                                    isSearching: false, truncatedAt: nil, mode: .conversations, moreBeyond: true)
        XCTAssertEqual(paged.detail, "300+ conversations")
        let hidden = MailboxTitle.of(selection: .systemLabel(id: "SPAM", name: "Spam"), rowCount: 0,
                                     isSearching: false, truncatedAt: nil, mode: .messages,
                                     filter: .unread, moreBeyond: true)
        XCTAssertEqual(hidden.detail, "No messages loaded, unread")
    }

    /// Where a search looked, as Apple Mail's "Inbox, 98 results" (founder, 2026-11-05): the scope is
    /// a toolbar button now, not a second toolbar row, so the title is what says which way it is set.
    func testASearchNamesWhereItLooked() {
        func search(_ rows: Int, place: String, query: String = "x", truncatedAt: Int? = nil) -> MailboxTitle {
            MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"), rowCount: rows,
                            isSearching: true, truncatedAt: truncatedAt, mode: .conversations,
                            query: query, searchPlace: place)
        }
        XCTAssertEqual(search(98, place: "Inbox").name, "Search")
        XCTAssertEqual(search(98, place: "Inbox").detail, "Inbox, 98 results")
        XCTAssertEqual(search(1, place: "All Mail").detail, "All Mail, 1 result")
        XCTAssertEqual(search(0, place: "Inbox").detail, "No results for “x” in Inbox")
        XCTAssertEqual(search(0, place: "All Mail", query: "").detail, "No results in All Mail")
        XCTAssertEqual(search(cap, place: "Inbox", truncatedAt: cap).detail, "Inbox, first \(cap) matches")
    }

    func testSingularForOne() {
        // "1 messages" is the kind of thing that makes an app look unfinished.
        let t = MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"),
                                rowCount: 1, isSearching: false, truncatedAt: nil, mode: .conversations)
        XCTAssertEqual(t.detail, "1 conversation")
    }

    func testEmptyMailboxSaysSoRatherThanZero() {
        let t = MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"),
                                rowCount: 0, isSearching: false, truncatedAt: nil, mode: .conversations)
        XCTAssertEqual(t.detail, "No conversations")
    }

    func testSearchingCountsResultsNotMessages() {
        let t = MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"),
                                rowCount: 37, isSearching: true, truncatedAt: nil, mode: .conversations)
        XCTAssertEqual(t.name, "Search", "the mailbox is not what is on screen while searching")
        XCTAssertEqual(t.detail, "37 results")
    }

    func testHittingTheCapSaysTheListIsPartial() {
        // The whole reason this slot is worth building. `LiveSearch.resultLimit` truncates newest-first
        // and nothing else in the UI admits it, so a broad search silently shows a slice.
        //
        // The row count and the limit are in DIFFERENT UNITS on purpose here: 200 matched MESSAGES
        // landing in 60 THREADS is the ordinary case, and it is exactly the case the old code got
        // wrong. It compared the row count against the limit, so it announced "60 results" and the
        // truncation was never admitted. Anything that reintroduces a count comparison fails this.
        let t = MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"),
                                rowCount: 60, isSearching: true, truncatedAt: cap, mode: .conversations)
        XCTAssertEqual(t.detail, "First 200 matches")
    }

    func testAFullListThatWasNotTruncatedReportsItsRealCount() {
        // The other half, and the reason truncation is reported rather than inferred: a search can
        // legitimately return as many rows as the limit without having dropped anything. Claiming
        // "First 200 matches" there would be the same lie in the opposite direction.
        let t = MailboxTitle.of(selection: nil, rowCount: cap, isSearching: true, truncatedAt: nil, mode: .conversations)
        XCTAssertEqual(t.detail, "200 results")
    }

    func testSearchingSingularAndEmpty() {
        let one = MailboxTitle.of(selection: nil, rowCount: 1, isSearching: true, truncatedAt: nil, mode: .conversations)
        let none = MailboxTitle.of(selection: nil, rowCount: 0, isSearching: true, truncatedAt: nil, mode: .conversations)
        XCTAssertEqual(one.detail, "1 result")
        XCTAssertEqual(none.detail, "No results")
    }

    func testNoSelectionHasNoName() {
        // Reachable at launch, in the window before `start()` selects anything.
        let t = MailboxTitle.of(selection: nil, rowCount: 0, isSearching: false, truncatedAt: nil, mode: .conversations)
        XCTAssertEqual(t.name, "")
        XCTAssertEqual(t.detail, "No conversations")
    }

    func testUsesTheSidebarItemsOwnName() {
        // Not a hardcoded map: a user label must title itself.
        let t = MailboxTitle.of(selection: .userLabel(UserLabel(account: Account.migratedID, labelID: "Label_3", name: "Mercury")),
                                rowCount: 2, isSearching: false, truncatedAt: nil, mode: .conversations)
        XCTAssertEqual(t.name, "Mercury")
    }

    func testMessageModeCountsMessages() {
        // Fails if the count ignores the mode, which would call message rows "conversations".
        func detail(_ count: Int) -> String {
            MailboxTitle.of(selection: .systemLabel(id: "INBOX", name: "Inbox"), rowCount: count,
                            isSearching: false, truncatedAt: nil, mode: .messages).detail
        }
        XCTAssertEqual(detail(0), "No messages")
        XCTAssertEqual(detail(1), "1 message")
        XCTAssertEqual(detail(24), "24 messages")
    }

    func testSearchWordingIsTheSameInBothModes() {
        // Fails if the mode leaks into the search branch, which counts results rather than rows.
        for mode in [ListMode.conversations, .messages] {
            XCTAssertEqual(MailboxTitle.of(selection: nil, rowCount: 37, isSearching: true, truncatedAt: nil,
                                           mode: mode).detail, "37 results")
            XCTAssertEqual(MailboxTitle.of(selection: nil, rowCount: 60, isSearching: true, truncatedAt: cap,
                                           mode: mode).detail, "First 200 matches")
        }
    }
}

/// The non-label sidebar items. Only `.systemLabel`/`.userLabel` were covered, so `.allMail`,
/// `.outbox` and `.category` could each be renamed to anything with the suite green (verified).
final class MailboxTitleNameTests: XCTestCase {
    private func name(_ item: SidebarItem) -> String {
        MailboxTitle.of(selection: item, rowCount: 0, isSearching: false, truncatedAt: nil, mode: .conversations).name
    }

    func testNamesEveryNonLabelItem() {
        XCTAssertEqual(name(.allMail), "All Mail")
        XCTAssertEqual(name(.outbox), "Outbox")
    }

    func testACategoryTitlesItselfFromItsOwnDisplayName() {
        // Never a hardcoded map here — the category owns its name, same rule as a user label.
        XCTAssertEqual(name(.category(.promotions)), MailCategory.promotions.displayName)
        XCTAssertEqual(name(.category(.forums)), MailCategory.forums.displayName)
    }
}

/// The chrome band's value is what separates it from the content columns it covers, and until the
/// GRE-470 review nothing asserted against the surface it actually touches.
///
/// The band's neighbour is `NSColor.windowBackgroundColor`: `MailListView` and `ReadingPaneView` both
/// fill with it, and the band is drawn over exactly those two columns. The assertions here were
/// `chrome != bg` and `chrome != surface`, and neither is that relationship, so setting
/// `Palette.light.chrome` to "#FFFFFF" passed the entire suite while flattening the light band into
/// the light ground (verified by mutation, 2026-09-16). That is GRE-432's first lesson, "when two
/// surfaces share a colour, fill cannot be what separates them", recurring inside the test family
/// built because of it.
final class PaletteSurfaceTests: XCTestCase {
    /// `NSColor.windowBackgroundColor` as it resolves on this machine (macOS 27.0), measured
    /// 2026-09-16: #FFFFFF in aqua, #1E1E1E in darkAqua. Pinned rather than resolved live, so the
    /// assertion does not depend on a drawing appearance being available in a headless test process.
    /// If a future macOS moves these, this pin going stale is the loud failure, which is the point.
    private let contentGroundLight = DSColor.hex("#FFFFFF")
    private let contentGroundDark = DSColor.hex("#1E1E1E")

    func testTheChromeBandIsDistinctFromTheContentGroundInBothThemes() {
        // The load-bearing one. If the band matches the columns under it there is no band, only a
        // flat window top, which is the inversion GRE-470 set out to fix.
        XCTAssertNotEqual(Palette.light.chrome, contentGroundLight,
                          "the light band would vanish into the message list and reading pane")
        XCTAssertNotEqual(Palette.dark.chrome, contentGroundDark,
                          "the dark band would vanish into the message list and reading pane")
    }

    func testTheChromeBandIsDistinctFromTheBrandGroundInBothThemes() {
        // Weaker than the assertion above and kept for what it does cover: `palette.bg` is the
        // Farnsworth brand ground, which no chrome surface paints any more, so this cannot see the
        // flattening case. It only stops the band silently taking the brand value back.
        XCTAssertNotEqual(Palette.light.chrome, Palette.light.bg)
        XCTAssertNotEqual(Palette.dark.chrome, Palette.dark.bg)
    }

    func testTheChromeBandIsDistinctFromTheCardSurfaceInDark() {
        // Dark `surface` is what the reading pane's message cards fill with. If the band matched it
        // the top of the window would read as another card rather than as chrome.
        XCTAssertNotEqual(Palette.dark.chrome, Palette.dark.surface)
    }

    func testCardsAreDistinguishableFromTheirBorderInBothThemes() {
        // The cards lost their only separation once the pane ground became `windowBackgroundColor`;
        // the border is now load-bearing, so it must not collapse into the fill.
        XCTAssertNotEqual(Palette.light.border, Palette.light.surface)
        XCTAssertNotEqual(Palette.dark.border, Palette.dark.surface)
    }
}

/// `AppearanceSetting.rawValue` IS the `@AppStorage` key contract: renaming a case silently resets
/// every user's stored choice to `.system`.
final class AppearanceSettingTests: XCTestCase {
    func testEveryCaseRoundTripsThroughItsStoredRawValue() {
        for setting in AppearanceSetting.allCases {
            XCTAssertEqual(AppearanceSetting(rawValue: setting.rawValue), setting)
        }
    }

    func testTheStoredKeysAreTheOnesAlreadyOnDisk() {
        XCTAssertEqual(AppearanceSetting.system.rawValue, "system")
        XCTAssertEqual(AppearanceSetting.light.rawValue, "light")
        XCTAssertEqual(AppearanceSetting.dark.rawValue, "dark")
    }

    func testTheStorageKeyItselfIsPinned() {
        // The raw values above are only half the contract; the key is the other half. Three views read
        // it (View > Appearance, the launch applier and Settings), so it is one constant, pinned here.
        XCTAssertEqual(AppearanceSetting.storageKey, "appearance")
    }

    func testEveryCaseIsOfferedInTheMenu() {
        XCTAssertEqual(AppearanceSetting.allCases.count, 3)
        XCTAssertFalse(AppearanceSetting.allCases.contains { $0.title.isEmpty })
    }
}

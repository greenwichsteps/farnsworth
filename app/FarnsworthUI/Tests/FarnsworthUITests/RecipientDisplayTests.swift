import XCTest
@testable import FarnsworthUI

/// GRE-483: how many recipient tokens a collapsed header shows.
///
/// Recipients became individual tokens so each one can be copied and acted on, which means the line can
/// no longer truncate as one string the way `names.joined(", ")` did. Without a cap, a mailing list
/// pushes the message body off the screen.
final class RecipientDisplayTests: XCTestCase {
    private func people(_ n: Int) -> [Person] {
        (0..<n).map { Person(name: "Person \($0)", address: "p\($0)@x.com") }
    }

    func testAShortListIsShownWhole() {
        let r = RecipientDisplay.split(people(3), expanded: false)
        XCTAssertEqual(r.shown.count, 3)
        XCTAssertEqual(r.hidden, 0)
    }

    func testExactlyTheLimitIsShownWhole() {
        let r = RecipientDisplay.split(people(RecipientDisplay.collapsedLimit), expanded: false)
        XCTAssertEqual(r.shown.count, RecipientDisplay.collapsedLimit)
        XCTAssertEqual(r.hidden, 0)
    }

    /// Hiding ONE recipient behind a "+1 more" costs a click to reveal something that would have fit.
    /// The overflow control takes about as much room as the token it would have replaced.
    func testOneOverTheLimitIsStillShownWhole() {
        let r = RecipientDisplay.split(people(RecipientDisplay.collapsedLimit + 1), expanded: false)
        XCTAssertEqual(r.shown.count, RecipientDisplay.collapsedLimit + 1)
        XCTAssertEqual(r.hidden, 0, "a single extra is shown rather than hidden behind a click")
    }

    func testALongListIsCappedAndReportsTheRemainder() {
        let r = RecipientDisplay.split(people(20), expanded: false)
        XCTAssertEqual(r.shown.count, RecipientDisplay.collapsedLimit)
        XCTAssertEqual(r.hidden, 20 - RecipientDisplay.collapsedLimit)
    }

    /// The shown ones are the FIRST ones, in header order. To and Cc order carries meaning.
    func testTheShownRecipientsAreTheFirstInOrder() {
        let r = RecipientDisplay.split(people(20), expanded: false)
        XCTAssertEqual(r.shown.map(\.address), (0..<RecipientDisplay.collapsedLimit).map { "p\($0)@x.com" })
    }

    func testExpandingShowsEveryone() {
        let r = RecipientDisplay.split(people(20), expanded: true)
        XCTAssertEqual(r.shown.count, 20)
        XCTAssertEqual(r.hidden, 0)
    }

    func testAnEmptyListHasNothingToShowOrHide() {
        let r = RecipientDisplay.split([], expanded: false)
        XCTAssertTrue(r.shown.isEmpty)
        XCTAssertEqual(r.hidden, 0)
    }
}

/// GRE-483 follow-up: the hover highlight has to be visible, and readable on top of itself.
final class AddressTokenColorTests: XCTestCase {
    /// The founder's report was that a neutral `palette.hover` fill was too low contrast against the
    /// header, with another Mac mail app and Apple Mail both using an obvious blue. The app already had that
    /// convention: `MailListView` paints its selected row with `NSColor.selectedContentBackgroundColor`
    /// and white `onSelection` text. The token reuses it rather than inventing a second blue.
    func testHoveringUsesTheSelectionForegroundInBothThemes() {
        XCTAssertEqual(AddressToken.foreground(hovering: true, isSender: true, palette: .dark),
                       Palette.dark.onSelection)
        XCTAssertEqual(AddressToken.foreground(hovering: true, isSender: true, palette: .light),
                       Palette.light.onSelection)
    }

    /// The GRE-396 lesson, pinned at a new call site. `onAccent` is near-black in dark mode, so using it
    /// on the saturated selection blue renders near-black-on-blue: exactly the unreadable combination
    /// that cost a live-verify round on the thread list.
    func testHoveringNeverUsesOnAccent() {
        XCTAssertNotEqual(AddressToken.foreground(hovering: true, isSender: true, palette: .dark),
                          Palette.dark.onAccent,
                          "onAccent is near-black in dark mode and would be unreadable on the blue")
    }

    /// Not hovering, the token is ordinary header text: the sender reads at full strength, a recipient
    /// recedes, which is how the header looked before it became interactive.
    func testRestingColorsDistinguishTheSenderFromARecipient() {
        XCTAssertEqual(AddressToken.foreground(hovering: false, isSender: true, palette: .dark),
                       Palette.dark.text)
        XCTAssertEqual(AddressToken.foreground(hovering: false, isSender: false, palette: .dark),
                       Palette.dark.textMuted)
    }

    /// Commas between recipients, as another Mac mail app writes them (founder, 2026-12-07): after every name but
    /// the last, and after the last one shown when a "+N more" follows it.
    func testACommaFollowsEveryNameButTheLast() {
        XCTAssertEqual((0..<3).map { RecipientDisplay.takesComma(at: $0, shown: 3, hidden: 0) },
                       [true, true, false])
        XCTAssertEqual(RecipientDisplay.takesComma(at: 0, shown: 1, hidden: 0), false, "one recipient, no comma")
    }

    func testTheLastShownNameTakesACommaBeforeTheMoreButton() {
        XCTAssertEqual((0..<5).map { RecipientDisplay.takesComma(at: $0, shown: 5, hidden: 3) },
                       [true, true, true, true, true])
    }
}

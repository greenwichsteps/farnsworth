import XCTest
@testable import FarnsworthUI

/// A regression guard on one mapping, deliberately narrow.
///
/// The founder reported that Important and Spam were indistinguishable in the sidebar. They were
/// `exclamationmark.circle` and `exclamationmark.octagon`: the same glyph inside two containers
/// whose outlines converge at the sidebar's 15pt rendering. Note what this test does NOT do. Every
/// symbol in `SidebarItem.icon` was already distinct, so asserting distinctness would have passed on
/// the broken code. Visual confusability is not mechanically observable, so the only useful guard is
/// pinning the replacement with its reason attached.
final class SidebarItemIconTests: XCTestCase {
    private func icon(_ id: String) -> String {
        SidebarItem.systemLabel(id: id, name: id).icon
    }

    func testImportantUsesGmailsImportanceMarkerRatherThanAnExclamationMark() {
        // Gmail's own importance marker is the double chevron. Any exclamation-mark variant here recreates the report.
        XCTAssertEqual(icon("IMPORTANT"), "chevron.forward.2",
                       "Important must not go back to an exclamation mark: it collides with Spam's octagon at sidebar size")
        XCTAssertFalse(icon("IMPORTANT").hasPrefix("exclamationmark"),
                       "any exclamationmark.* variant reintroduces the collision with Spam")
    }

    /// The founder (2026-12-10): with the sidebar focused, the selected Inbox showed no icon at all. The glyph was
    /// a fixed accent color, and macOS paints a focused list's selected row in that same accent, so it drew blue
    /// on blue. On that row (SwiftUI reports `.increased` prominence) the glyph takes the selection's text color,
    /// as the message list's emphasized rows do; everywhere else it keeps the accent.
    func testTheGlyphLeavesTheAccentOnlyOnTheEmphasizedSelectedRow() {
        XCTAssertTrue(SidebarGlyph.onSelection(.increased), "blue on the accent-colored selection is invisible")
        XCTAssertFalse(SidebarGlyph.onSelection(.standard), "an unselected or unfocused row keeps the accent glyph")
    }

    func testSpamKeepsTheStopSign() {
        // The octagon stays because the stop sign is the stronger of the two conventions; Important
        // is the one that moved.
        XCTAssertEqual(icon("SPAM"), "exclamationmark.octagon")
    }
}

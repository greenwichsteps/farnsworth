import XCTest
@testable import FarnsworthUI

/// GRE-472. The policy, not the focus itself: whether AppKit actually moves first responder is the
/// half no test in this package can see, and it is on the founder's live-verify list.
final class ListFocusPolicyTests: XCTestCase {
    func testItTakesFocusOnTheFirstEvaluationWhenTheListHasRows() {
        var policy = ListFocusPolicy()
        XCTAssertTrue(policy.shouldTakeFocus(rowCount: 12))
    }

    /// The first cut stayed ARMED through an empty launch and fired on whatever made the list
    /// non-empty first. This account sits at inbox zero, so that was typing in the search field,
    /// which would have pulled focus out of it mid-word. At inbox zero there is nothing to arrow
    /// through, so declining is both safer and correct.
    func testAnEmptyFirstEvaluationDeclinesAndStaysDeclined() {
        var policy = ListFocusPolicy()
        XCTAssertFalse(policy.shouldTakeFocus(rowCount: 0))

        XCTAssertFalse(policy.shouldTakeFocus(rowCount: 8),
                       "the attempt survived an empty launch and ambushed a later list change")
    }

    /// The half that matters more than the fix. Re-taking focus on list changes would yank it out of
    /// the sidebar the instant the user clicked a mailbox, and out of the search field on every
    /// keystroke that narrowed the results, which is worse than arrows walking the mailboxes.
    func testItNeverTakesFocusASecondTime() {
        var policy = ListFocusPolicy()
        XCTAssertTrue(policy.shouldTakeFocus(rowCount: 5))

        XCTAssertFalse(policy.shouldTakeFocus(rowCount: 9), "a mailbox switch stole focus back")
        XCTAssertFalse(policy.shouldTakeFocus(rowCount: 1), "a search narrowing stole focus back")
        XCTAssertFalse(policy.shouldTakeFocus(rowCount: 0))
        XCTAssertFalse(policy.shouldTakeFocus(rowCount: 40))
    }

    // A new table for another mailbox's rows (`MailListModel.listIdentity`) drops the old one, and with
    // it keyboard focus: arrows did nothing after a switch until this (responsiveness pass, 2026-12-04).
    func testARebuiltListGetsFocusBackWhenItHadIt() {
        var rebuild = ListRebuildFocus()
        rebuild.note(.list)
        rebuild.note(nil)   // the old table going away
        XCTAssertTrue(rebuild.shouldRefocus(current: nil))
    }

    func testARebuiltListLeavesFocusWhereTheUserPutIt() {
        var rebuild = ListRebuildFocus()
        rebuild.note(.list)
        rebuild.note(.sidebar)   // clicked a mailbox
        XCTAssertFalse(rebuild.shouldRefocus(current: .sidebar))
        XCTAssertFalse(rebuild.shouldRefocus(current: nil), "the sidebar had it last")
    }

    func testFocusSomewhereElseNowIsNeverTaken() {
        var rebuild = ListRebuildFocus()
        rebuild.note(.list)
        XCTAssertFalse(rebuild.shouldRefocus(current: .sidebar))
    }
}

import XCTest
@testable import FarnsworthUI

/// GRE-567 (a narrow pane squeezed a sent message's recipients to "To: (") and the founder's narrow-pane
/// screenshot beside another Mac mail app (2026-12-05: every address cut to "someone@g…").
final class RecipientsAndActionsLayoutTests: XCTestCase {
    typealias L = RecipientsAndActionsLayout
    let layout = L(spacing: 8, labelGap: 4, itemSpacing: 4, lineSpacing: 4, groupSpacing: 2)
    let actions = L.Piece(role: .actions, size: CGSize(width: 100, height: 22))
    func label(_ w: CGFloat = 22) -> L.Piece { L.Piece(role: .label, size: CGSize(width: w, height: 17)) }
    func person(_ w: CGFloat) -> L.Piece { L.Piece(role: .item(inset: 4), size: CGSize(width: w, height: 19)) }

    func testAWidePaneKeepsThePeopleBesideTheLabelAndTheButtonsTopRight() {
        let a = layout.arrange([actions, label(), person(150), person(150)], width: 600)
        XCTAssertFalse(a.under)
        XCTAssertEqual(a.frames[2].minX, 26, "the first person right after \"To:\"")
        XCTAssertEqual(a.frames[0].minX, 500)
        XCTAssertEqual(a.frames[0].minY, 0)
    }

    /// The room beside the buttons is 300 - 100 - 8 - 26 = 166: a person of 180 would be cut off there.
    func testAPersonWhoWouldBeCutOffMovesThePeopleUnderTheButtonsAtFullWidth() {
        let a = layout.arrange([actions, label(), person(180), person(180)], width: 300)
        XCTAssertTrue(a.under)
        XCTAssertEqual(a.frames[1].minY, 2.5, "\"To:\" centred on the buttons' line")
        XCTAssertEqual(a.frames[2].minY, 26, "the people start under that line")
        XCTAssertEqual(a.frames[2].minX, -4, "flush with the label, the hover inset hanging outside")
        XCTAssertEqual(a.frames[2].width, 180, "whole, not cut")
        XCTAssertEqual(a.frames[3].minX, -4, "the second wraps to its own line at full width")
        XCTAssertEqual(a.frames[3].minY, 26 + 19 + 4)
        XCTAssertEqual(a.height, 26 + 19 + 4 + 19)
    }

    func testEveryoneFittingBesideTheButtonsStaysBeside() {
        XCTAssertFalse(layout.arrange([actions, label(), person(166)], width: 300).under)
        XCTAssertTrue(layout.arrange([actions, label(), person(167)], width: 300).under)
    }

    func testUnderAFurtherLabelGetsALineAboveItsPeople() {
        let a = layout.arrange([actions, label(), person(180), label(24), person(60)], width: 300)
        XCTAssertTrue(a.under)
        let toBottom = a.frames[2].maxY
        XCTAssertEqual(a.frames[3].minY, toBottom + 2, "\"Cc:\" under the To people")
        XCTAssertEqual(a.frames[4].minY, a.frames[3].maxY + 4, "its people under it")
    }

    func testAPersonWiderThanThePaneIsCappedToIt() {
        let a = layout.arrange([actions, label(), person(900)], width: 300)
        XCTAssertEqual(a.frames[2].width, 300)
    }

    /// Spec §9.4: with no recipients the buttons keep a line of their own and no gap opens above them.
    func testWithNoRecipientsOnlyTheButtonsLine() {
        let a = layout.arrange([actions], width: 100)
        XCTAssertFalse(a.under)
        XCTAssertEqual(a.height, 22)
        XCTAssertEqual(a.frames[0].minX, 0)
    }
}

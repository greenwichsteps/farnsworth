import XCTest
@testable import FarnsworthUI

/// Line breaking for the subject-and-chips header (GRE-447 spec §9.6).
final class FlowLayoutTests: XCTestCase {
    func testItemsThatFitShareOneLine() {
        XCTAssertEqual(FlowLayout.rows(widths: [40, 40, 40], maxWidth: 200, spacing: 8), [[0, 1, 2]])
    }

    func testItWrapsWhenTheNextItemPlusSpacingWouldOverflow() {
        XCTAssertEqual(FlowLayout.rows(widths: [100, 100], maxWidth: 200, spacing: 8), [[0], [1]],
                       "100 + 8 + 100 = 208 > 200")
    }

    func testSpacingCountsOnlyBetweenItems() {
        XCTAssertEqual(FlowLayout.rows(widths: [96, 96], maxWidth: 200, spacing: 8), [[0, 1]],
                       "96 + 8 + 96 = 200 fits exactly")
    }

    func testAnItemWiderThanTheLineGetsALineOfItsOwn() {
        XCTAssertEqual(FlowLayout.rows(widths: [500, 40, 40], maxWidth: 200, spacing: 8), [[0], [1, 2]])
    }

    func testNoItemsMeansNoLines() {
        XCTAssertEqual(FlowLayout.rows(widths: [], maxWidth: 200, spacing: 8), [])
    }

    // Expand/Collapse All rides at the right end of the subject block's last line, so the subject
    // keeps the full width (founder, 2026-12-05: beside it, the button squeezed every subject line).
    func testThePinnedLastItemSitsAtTheRightEndOfTheLastLine() {
        let xs = FlowLayout.xPositions(widths: [60, 40, 20], maxWidth: 200, spacing: 8, pinsLast: true)
        XCTAssertEqual(xs, [0, 68, 180], "subject, chip, then the button flush right on that line")
    }

    func testThePinnedItemWrapsToItsOwnLineWhenTheLastLineIsFull() {
        XCTAssertEqual(FlowLayout.rows(widths: [200, 20], maxWidth: 200, spacing: 8), [[0], [1]])
        XCTAssertEqual(FlowLayout.xPositions(widths: [200, 20], maxWidth: 200, spacing: 8, pinsLast: true),
                       [0, 180], "a subject the full width: the button on the next line, still flush right")
    }

    func testWithoutPinningTheLastItemFlowsLeft() {
        XCTAssertEqual(FlowLayout.xPositions(widths: [60, 40, 20], maxWidth: 200, spacing: 8, pinsLast: false),
                       [0, 68, 116])
    }
}

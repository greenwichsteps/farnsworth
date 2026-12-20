import XCTest
@testable import FarnsworthUI

/// The pure half of `ListLayoutProbe`: which visible rows are measured far shorter than their
/// neighbours. The probe's AppKit half cannot produce a genuinely collapsed row headlessly (the
/// defect needs an occluded window), so the rule itself is what these tests pin.
final class CollapsedRowDetectorTests: XCTestCase {
    func testRowsOfEqualHeightAreNeverFlagged() {
        XCTAssertEqual(CollapsedRowDetector.collapsed(heights: [73, 73, 73, 73]), [])
    }

    func testOneRowAtTheOneLineEstimateAmongFullRowsIsFlagged() {
        XCTAssertEqual(CollapsedRowDetector.collapsed(heights: [73, 73, 24, 73, 73]), [2])
    }

    func testTwoCollapsedRowsAreBothFlagged() {
        XCTAssertEqual(CollapsedRowDetector.collapsed(heights: [24, 73, 73, 24, 73]), [0, 3])
    }

    func testFewerThanThreeRowsHaveNoMeaningfulMedian() {
        XCTAssertEqual(CollapsedRowDetector.collapsed(heights: []), [])
        XCTAssertEqual(CollapsedRowDetector.collapsed(heights: [24]), [])
        XCTAssertEqual(CollapsedRowDetector.collapsed(heights: [73, 24]), [])
    }

    func testALegitimatelyTallerRowIsNeverFlagged() {
        XCTAssertEqual(CollapsedRowDetector.collapsed(heights: [73, 73, 120, 73]), [])
    }

    /// The threshold is 70% of the median: just under it is flagged, at it is not.
    func testTheThresholdIsSeventyPercentOfTheMedian() {
        XCTAssertEqual(CollapsedRowDetector.collapsed(heights: [100, 100, 100, 69.9]), [3])
        XCTAssertEqual(CollapsedRowDetector.collapsed(heights: [100, 100, 100, 70]), [])
    }

    /// With an even count the median is the mean of the middle two, so it is not dragged down by a
    /// collapsed row sitting in the lower half.
    func testAnEvenCountUsesTheMeanOfTheMiddleTwo() {
        XCTAssertEqual(CollapsedRowDetector.median([24, 73, 73, 73]), 73)
        XCTAssertEqual(CollapsedRowDetector.median([10, 20, 30, 40]), 25)
    }
}

import XCTest
import SwiftUI
@testable import FarnsworthUI

/// The width thresholds that decide when the sidebar gets out of the way (GRE-428).
///
/// The dead band is the whole point. A policy that answered at every width would fight the user's own
/// toggle — collapse at 900 and it would re-expand on the next layout pass — so between the two
/// thresholds the policy deliberately has NO opinion and whatever is on screen stays.
final class SidebarCollapsePolicyTests: XCTestCase {
    func testCollapsesWhenTheWindowIsNarrow() {
        XCTAssertEqual(SidebarCollapsePolicy.visibility(forWidth: SidebarCollapsePolicy.collapseBelow - 1),
                       .doubleColumn)
    }

    func testExpandsWhenTheWindowIsWide() {
        XCTAssertEqual(SidebarCollapsePolicy.visibility(forWidth: SidebarCollapsePolicy.expandAbove + 1),
                       .all)
    }

    func testHasNoOpinionInsideTheDeadBand() {
        // Between the thresholds the user's manual choice must survive, so the policy abstains.
        // Derived from the band, not a magic number: a hardcoded width here silently fell INSIDE the
        // collapse zone when the thresholds moved, and the test then failed for the wrong reason.
        let middle = (SidebarCollapsePolicy.collapseBelow + SidebarCollapsePolicy.expandAbove) / 2
        XCTAssertNil(SidebarCollapsePolicy.visibility(forWidth: middle))
    }

    func testTheDeadBandIsWideEnoughToStopOscillation() {
        // Collapsing does not change the WINDOW width (only the split inside it), so there is no
        // direct feedback loop — but a narrow band would still flap on a slow drag or a resize
        // animation overshoot. Assert a real gap rather than trusting two magic numbers to differ.
        //
        // Was 100, now 50. Not because flapping stopped mattering: the founder's "re-expand before
        // half screen" rule caps the band at 95 on their 1710pt display, so 100 was unsatisfiable
        // alongside it. 50 is what still damps a drag; the band is 60 today.
        let collapse = SidebarCollapsePolicy.collapseBelow
        let expand = SidebarCollapsePolicy.expandAbove
        XCTAssertGreaterThan(expand - collapse, 50, "thresholds too close to damp a drag")
    }

    func testTheThresholdsThemselvesAreInTheDeadBand() {
        // Boundary check: exactly ON a threshold is "no opinion", so a window parked precisely there
        // cannot be flipped back and forth by sub-point layout jitter.
        XCTAssertNil(SidebarCollapsePolicy.visibility(forWidth: SidebarCollapsePolicy.collapseBelow))
        XCTAssertNil(SidebarCollapsePolicy.visibility(forWidth: SidebarCollapsePolicy.expandAbove))
    }
}

extension SidebarCollapsePolicyTests {
    func testTheCollapseThresholdIsReachable() {
        // The one that would have caught a dead feature. A three-column window cannot be narrower than
        // its columns allow, so a collapse threshold BELOW that floor can never fire: the drag stops at
        // the floor with the sidebar still showing. Measured 2026-09-10 — threshold 700, floor 779,
        // sidebar never collapsed, and no test failed. Nothing about the code looked wrong.
        // With a MARGIN, not merely greater. `threeColumnFloor` is modelled from the column minimums
        // and the real floor measured 779 against its 770 — so a threshold of, say, 775 would pass a
        // bare `>` and still be unreachable, which is the same dead feature with a green test.
        XCTAssertGreaterThan(SidebarCollapsePolicy.collapseBelow,
                             MailboxColumns.threeColumnFloor + MailboxColumns.floorModellingMargin,
                             "the window can never get narrow enough to trigger the collapse")
    }

    func testExpandingLeavesRoomForAllThreeColumns() {
        // The mirror: re-expanding at a width the three columns do not fit would immediately clip them.
        //
        // Against the floor PLUS the modelling margin, matching the collapse side. The weak form
        // (>= floor alone) cannot catch an expand threshold parked between the modelled floor and the
        // measured one, which is the gap `floorModellingMargin` exists to describe.
        XCTAssertGreaterThan(SidebarCollapsePolicy.expandAbove,
                             MailboxColumns.threeColumnFloor + MailboxColumns.floorModellingMargin)
    }
}

/// The band inset, whose allowance macOS 27 removed.
///
/// `bandInset` used to add `panelShadowReach` on top of the measured edge, to clear the shadow the
/// macOS 26 glass sidebar panel cast into the content column. macOS 27 has no such panel, so the
/// allowance and its test are gone and the band starts exactly at the edge (GRE-470).
final class BandInsetTests: XCTestCase {
    func testACollapsedSidebarGetsNoInset() {
        // The tracked edge keeps its last EXPANDED value once the sidebar stops reporting geometry, so
        // without this gate the band would start mid-window and leave a gap at its leading edge.
        XCTAssertEqual(MailboxColumns.bandInset(sidebarTrailing: 228, sidebarVisible: false), 0)
    }

    func testAVisibleSidebarGetsExactlyItsMeasuredEdge() {
        // Exactly the edge, with nothing added. An allowance here is what left 8pt of the message
        // list's own ground showing in the titlebar strip when GRE-470 tested a hardcoded 228 against
        // a real edge of 220.
        XCTAssertEqual(MailboxColumns.bandInset(sidebarTrailing: 220, sidebarVisible: true), 220)
    }

    func testATransientNegativeEdgeIsClamped() {
        // The first geometry pass can report zero or a negative during window restore.
        XCTAssertEqual(MailboxColumns.bandInset(sidebarTrailing: -40, sidebarVisible: true), 0)
    }
}

/// The reachability invariant, from the other side.
final class ColumnFloorTests: XCTestCase {
    func testTheWindowCanActuallyReachACollapsedWidth() {
        // The mirror of `testTheCollapseThresholdIsReachable`. That one proves the threshold sits above
        // the three-column floor; this one proves the window minimum sits BELOW the threshold, so a
        // drag can actually get there. Both are needed: satisfy one and the feature can still be dead.
        XCTAssertLessThan(MailboxColumns.twoColumnFloor, SidebarCollapsePolicy.collapseBelow)
    }
}

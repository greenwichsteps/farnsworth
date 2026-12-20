import AppKit
import XCTest
@testable import FarnsworthUI

/// The web view is sized to its content, so the pane owns vertical scrolling; wide email still scrolls
/// sideways inside the web view. A gesture's routing is decided once and remembered for the rest of the
/// gesture, so noisy early events cannot split it between the pane and the web view (GRE-447 live-verify,
/// rulings R15, R16, R19).
final class EmailScrollRoutingTests: XCTestCase {
    func testAVerticalGestureStaysForwardedThroughLaterHorizontalDominantEventsEndedAndMomentum() {
        var routing = EmailScrollRouting()
        XCTAssertTrue(routing.forwardsToPane(phase: .began, momentumPhase: [], deltaX: 0, deltaY: 12),
                      "a vertical .began locks the gesture to the pane")
        XCTAssertTrue(routing.forwardsToPane(phase: .changed, momentumPhase: [], deltaX: 12, deltaY: 0),
                      "a later horizontal-dominant .changed still follows the locked decision")
        XCTAssertTrue(routing.forwardsToPane(phase: .ended, momentumPhase: [], deltaX: 0, deltaY: 0))
        XCTAssertTrue(routing.forwardsToPane(phase: [], momentumPhase: .began, deltaX: 0, deltaY: 0))
        XCTAssertTrue(routing.forwardsToPane(phase: [], momentumPhase: .changed, deltaX: 3, deltaY: 0),
                      "momentum follows the vertical decision even though this event reads horizontal")
        XCTAssertTrue(routing.forwardsToPane(phase: [], momentumPhase: .ended, deltaX: 0, deltaY: 0))
    }

    func testAHorizontalGestureStaysInTheWebViewThroughLaterVerticalDominantEvents() {
        var routing = EmailScrollRouting()
        XCTAssertFalse(routing.forwardsToPane(phase: .began, momentumPhase: [], deltaX: 12, deltaY: 0),
                       "a horizontal .began locks the gesture to the web view")
        XCTAssertFalse(routing.forwardsToPane(phase: .changed, momentumPhase: [], deltaX: 0, deltaY: 12),
                       "a later vertical-dominant .changed still follows the locked decision")
        XCTAssertFalse(routing.forwardsToPane(phase: [], momentumPhase: .changed, deltaX: 0, deltaY: 5),
                       "momentum follows the horizontal decision even though this event reads vertical")
    }

    func testAMayBeginWithZeroDeltasLocksOnTheFirstEventWithARealDelta() {
        var routing = EmailScrollRouting()
        XCTAssertTrue(routing.forwardsToPane(phase: .mayBegin, momentumPhase: [], deltaX: 0, deltaY: 0),
                      "an all-zero .mayBegin is forwarded but does not lock a decision yet")
        XCTAssertFalse(routing.forwardsToPane(phase: .changed, momentumPhase: [], deltaX: 10, deltaY: 0),
                       "the first event with a real delta locks the gesture, horizontal here")
        XCTAssertFalse(routing.forwardsToPane(phase: .changed, momentumPhase: [], deltaX: 0, deltaY: 10),
                       "a later vertical-dominant event still follows the horizontal lock")
    }

    func testAPlainMouseWheelDecidesPerEventWithoutDisturbingARememberedGesture() {
        var routing = EmailScrollRouting()
        XCTAssertFalse(routing.forwardsToPane(phase: .began, momentumPhase: [], deltaX: 10, deltaY: 0),
                       "a horizontal gesture locks to the web view")
        XCTAssertTrue(routing.forwardsToPane(phase: [], momentumPhase: [], deltaX: 0, deltaY: 12),
                      "a plain wheel event decides for itself, vertical here")
        XCTAssertFalse(routing.forwardsToPane(phase: [], momentumPhase: .changed, deltaX: 0, deltaY: 5),
                       "the gesture's own momentum still reads the remembered horizontal decision")
    }

    func testANewGestureAfterAFinishedGestureReDecides() {
        var routing = EmailScrollRouting()
        XCTAssertTrue(routing.forwardsToPane(phase: .began, momentumPhase: [], deltaX: 0, deltaY: 12))
        XCTAssertTrue(routing.forwardsToPane(phase: .ended, momentumPhase: [], deltaX: 0, deltaY: 0))
        XCTAssertFalse(routing.forwardsToPane(phase: .began, momentumPhase: [], deltaX: 10, deltaY: 0),
                       "a fresh .began overwrites the finished gesture's decision")
    }

    func testAZeroDeltaPlainWheelEventTiesToThePane() {
        var routing = EmailScrollRouting()
        XCTAssertTrue(routing.forwardsToPane(phase: [], momentumPhase: [], deltaX: 0, deltaY: 0))
    }
}

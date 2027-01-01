import AppKit
import XCTest
@testable import FarnsworthUI

/// The self-driving walk (`OpenProbeWalk`): off unless asked, the keys it presses, and which list it
/// presses them in.
@MainActor
final class OpenProbeWalkTests: XCTestCase {
    func testItIsOffUnlessBothTheProbeAndTheWalkAreAskedFor() {
        XCTAssertNil(OpenProbeWalk.steps(probe: false, walk: 20))
        XCTAssertNil(OpenProbeWalk.steps(probe: true, walk: 0))
        XCTAssertNil(OpenProbeWalk.steps(probe: true, walk: -3))
        XCTAssertEqual(OpenProbeWalk.steps(probe: true, walk: 20), 20)
        XCTAssertEqual(OpenProbeWalk.steps(probe: true, walk: 5000), OpenProbeWalk.maxSteps)
    }

    /// Down through mail not stored yet, then back up through the same rows, now stored.
    func testItWalksDownThenBackUp() {
        XCTAssertEqual(OpenProbeWalk.keys(steps: 3), [125, 125, 125, 126, 126, 126])
    }

    /// The sidebar is a source list; the conversation list is the plain table left of the reading pane.
    func testItPicksTheConversationListNotTheSidebar() {
        let sidebar = OpenProbeWalk.Candidate(isSourceList: true, minX: 0, width: 220)
        let list = OpenProbeWalk.Candidate(isSourceList: false, minX: 220, width: 340)
        let other = OpenProbeWalk.Candidate(isSourceList: false, minX: 700, width: 300)
        XCTAssertEqual(OpenProbeWalk.pick([sidebar, other, list]), 2)
        XCTAssertNil(OpenProbeWalk.pick([sidebar]))
        XCTAssertNil(OpenProbeWalk.pick([OpenProbeWalk.Candidate(isSourceList: false, minX: 0, width: 0)]))
    }

    /// A posted key is a real key event: the list and the probe's "caused by an event" check see one.
    func testAPostedKeyIsADownArrowKeyEventOnTheAppsClock() throws {
        let e = try XCTUnwrap(OpenProbeWalk.keyEvent(code: 125, down: true, windowNumber: 7))
        XCTAssertEqual(e.type, .keyDown)
        XCTAssertEqual(e.keyCode, 125)
        XCTAssertEqual(e.charactersIgnoringModifiers, String(UnicodeScalar(NSDownArrowFunctionKey)!))
        XCTAssertEqual(e.windowNumber, 7)
        XCTAssertEqual(e.timestamp, ProcessInfo.processInfo.systemUptime, accuracy: 0.5)
        XCTAssertEqual(OpenProbeWalk.keyEvent(code: 126, down: false, windowNumber: 7)?.type, .keyUp)
    }
}

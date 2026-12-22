import XCTest
@testable import FarnsworthUI

/// Review (2026-10-02): Don't Save closes the window first and reverts the draft behind it, so quitting
/// right after must wait for that revert, or it is killed half-way (an orphan draft, or the edits the user
/// threw away left in Gmail).
@MainActor
final class PendingCloseWorkTests: XCTestCase {
    func testDrainWaitsForWorkStillRunning() async {
        let work = PendingCloseWork()
        var finished = false
        work.run {
            try? await Task.sleep(for: .milliseconds(150))
            finished = true
        }
        XCTAssertFalse(finished)
        await work.drain()
        XCTAssertTrue(finished, "drain returned before the close's work had finished")
        XCTAssertTrue(work.isEmpty)
    }

    func testDrainWithNothingPendingReturnsAtOnce() async {
        let work = PendingCloseWork()
        let start = ContinuousClock.now
        await work.drain()
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))   // only has to beat real work; 50 ms was a guess at the machine
    }
}

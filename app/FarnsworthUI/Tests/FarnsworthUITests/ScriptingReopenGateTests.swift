import XCTest
@testable import FarnsworthUI

/// GRE-655 final review: when the scripting bridge asks for the mailbox window. One reopen while one is
/// in flight (several commands arriving together open one window), but a window closed again after it
/// came up is reopened by the next request at once, not 30 s later.
final class ScriptingReopenGateTests: XCTestCase {
    let t0 = ContinuousClock().now

    func at(_ seconds: Double) -> ContinuousClock.Instant { t0 + .milliseconds(Int(seconds * 1000)) }

    func gate() -> ScriptingReopenGate {
        ScriptingReopenGate(launchGrace: .seconds(5), inFlightLimit: .seconds(30))
    }

    func testOneReopenWhileInFlight() {
        var g = gate()
        XCTAssertTrue(g.shouldReopen(hasMailbox: false, built: true, waitStart: t0, now: at(0)))
        XCTAssertFalse(g.shouldReopen(hasMailbox: false, built: true, waitStart: t0, now: at(0.25)))
        // A second request arriving while the first reopen is still on its way.
        XCTAssertFalse(g.shouldReopen(hasMailbox: false, built: true, waitStart: at(1), now: at(1)))
        // Nothing came up in 30 s: ask again.
        XCTAssertTrue(g.shouldReopen(hasMailbox: false, built: true, waitStart: t0, now: at(30)))
    }

    func testWindowClosedAgainAfterItCameUpReopensAtOnce() {
        var g = gate()
        XCTAssertTrue(g.shouldReopen(hasMailbox: false, built: true, waitStart: t0, now: at(0)))
        g.mailboxSeen()   // the reopened window came up; the first request ran
        // The user closes it; the next request, 3 s after the first reopen, opens it again.
        XCTAssertTrue(g.shouldReopen(hasMailbox: false, built: true, waitStart: at(3), now: at(3)))
    }

    func testAWindowThatExistsIsNeverReopened() {
        var g = gate()
        XCTAssertFalse(g.shouldReopen(hasMailbox: true, built: true, waitStart: t0, now: at(0)))
        XCTAssertFalse(g.shouldReopen(hasMailbox: true, built: true, waitStart: t0, now: at(40)))
    }

    /// A session seen while polling ends the in-flight reopen, too.
    func testSessionSeenByThePollClearsTheReopen() {
        var g = gate()
        XCTAssertTrue(g.shouldReopen(hasMailbox: false, built: true, waitStart: t0, now: at(0)))
        XCTAssertFalse(g.shouldReopen(hasMailbox: true, built: true, waitStart: t0, now: at(1)))
        XCTAssertTrue(g.shouldReopen(hasMailbox: false, built: true, waitStart: at(2), now: at(2)))
    }

    /// While the app is still launching (nothing built yet), wait out the grace before asking.
    func testLaunchGrace() {
        var g = gate()
        XCTAssertFalse(g.shouldReopen(hasMailbox: false, built: false, waitStart: t0, now: at(4.9)))
        XCTAssertTrue(g.shouldReopen(hasMailbox: false, built: false, waitStart: t0, now: at(5)))
    }

    /// A wait that gives up leaves nothing in flight for the next request.
    func testWaitEndedClearsTheReopen() {
        var g = gate()
        XCTAssertTrue(g.shouldReopen(hasMailbox: false, built: true, waitStart: t0, now: at(0)))
        g.waitEnded()
        XCTAssertTrue(g.shouldReopen(hasMailbox: false, built: true, waitStart: at(1), now: at(1)))
    }

    /// Live check 8 (2026-12-03): SwiftUI keeps a closed window's `@State`, so its `SessionModel`
    /// outlives the window and "a session exists" said nothing about whether a window was up. The
    /// bridge now asks whether a mailbox window is on screen or in the Dock.
    func testOnlyAShownOrMinimizedMailboxWindowCounts() {
        func up(_ id: String?, visible: Bool, minimized: Bool = false) -> Bool {
            ScriptingReopenGate.isMailboxWindow(identifier: id, mailboxID: "mailbox", visible: visible,
                                                minimized: minimized)
        }
        XCTAssertTrue(up("mailbox-AppWindow-1", visible: true))
        XCTAssertTrue(up("mailbox-AppWindow-2", visible: false, minimized: true))
        XCTAssertFalse(up("mailbox-AppWindow-1", visible: false), "closed: SwiftUI keeps it, hidden")
        XCTAssertFalse(up("com_apple_SwiftUI_Settings_window", visible: true))
        XCTAssertFalse(up("keyboard-shortcuts", visible: true))
        XCTAssertFalse(up("mailboxes-AppWindow-1", visible: true), "another scene whose id starts alike")
        XCTAssertFalse(up(nil, visible: true))
    }
}

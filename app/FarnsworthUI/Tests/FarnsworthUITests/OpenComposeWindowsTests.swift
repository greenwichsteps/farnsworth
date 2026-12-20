import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

/// Review 3-compose-send #7: quitting saves every open compose window that holds unsaved work, and
/// reports the ones whose save did not land, so `TerminationFlush` can ask before losing them.
@MainActor
final class OpenComposeWindowsTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing

    func testQuittingSavesADirtyComposeWindow() async throws {
        let c = FakeComposing()
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: c)
        let windows = OpenComposeWindows()
        windows.opened(m)
        XCTAssertFalse(windows.needsSaving, "an untouched window holds nothing to lose")
        m.to = "a@b.com"; m.subject = "S"; m.body = NSAttributedString(string: "typed just now")
        XCTAssertTrue(windows.needsSaving)
        await windows.settleForQuit()
        XCTAssertTrue(windows.riskAtQuit.isEmpty)
        XCTAssertEqual(c.saveDraftCallCount, 1, "the edits were not written before quitting")
    }

    func testASaveThatFailsIsReported() async throws {
        let c = FakeComposing()
        c.shouldThrow = true                        // offline
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: c)
        let windows = OpenComposeWindows()
        windows.opened(m)
        m.to = "a@b.com"; m.body = NSAttributedString(string: "unsaved")
        await windows.settleForQuit()
        XCTAssertEqual(windows.riskAtQuit, QuitRisk(unsaved: 1))
        XCTAssertTrue(windows.needsSaving)
    }

    func testAClosedWindowIsForgotten() async throws {
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: FakeComposing())
        let windows = OpenComposeWindows()
        windows.opened(m)
        m.body = NSAttributedString(string: "x")
        windows.closed(m)
        XCTAssertFalse(windows.needsSaving)
    }
}

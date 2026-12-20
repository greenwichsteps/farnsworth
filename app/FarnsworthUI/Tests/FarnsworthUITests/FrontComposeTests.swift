import XCTest
import AppKit
@testable import FarnsworthUI

/// Message > Send reaches the compose window in front (founder, 2026-11-10).
@MainActor
final class FrontComposeTests: XCTestCase {
    private func window() -> NSWindow {
        NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
    }

    func testTheKeyComposeWindowSends() {
        let front = FrontCompose()
        XCTAssertNil(front.send, "nothing to send with no compose window")
        var sent = 0
        let w = window()
        front.became(w, canSend: true) { sent += 1 }
        front.send?()
        XCTAssertEqual(sent, 1)
        front.left(w)
        XCTAssertNil(front.send, "Send stayed enabled after the compose window lost focus")
    }

    /// A second compose window that became key first already owns Send; the first one losing focus
    /// afterwards must not clear it.
    func testOnlyTheOwnerClearsIt() {
        let front = FrontCompose()
        let first = window(), second = window()
        var which = ""
        front.became(first, canSend: true) { which = "first" }
        front.became(second, canSend: true) { which = "second" }
        front.left(first)
        front.send?()
        XCTAssertEqual(which, "second", "the window that lost focus cleared the one in front")
    }
}

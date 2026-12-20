import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI

@MainActor
final class KeyboardShortcutsViewTests: XCTestCase {
    /// The window is built from the SAME table the router matches against, one row per action.
    func testTheWindowListsEveryGmailAction() {
        XCTAssertEqual(GmailKeymap.helpRows.count, KeyAction.allCases.count)
        XCTAssertEqual(KeyboardShortcutsView.windowID, "keyboard-shortcuts")
    }

    /// It renders, and is not clipped at its minimum width (the `RowOverflowTests` lesson: a window,
    /// not a bare hosting view).
    func testItRendersAtItsMinimumWidth() {
        let host = NSHostingView(rootView: KeyboardShortcutsView())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 700), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 300, "21 rows did not lay out")
        XCTAssertLessThanOrEqual(host.fittingSize.width, 380)
    }
}

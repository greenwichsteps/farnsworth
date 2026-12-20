import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// GRE-635: the Focus row in Settings > General (This Mac). The copy is founder-approved verbatim and the
/// URL is the one macOS answers for its Focus pane, so both are pinned.
@MainActor
final class FocusSettingsLinkTests: XCTestCase {
    func testCopyAndURLArePinned() {
        XCTAssertEqual(FocusSettingsLink.label, "Focus")
        XCTAssertEqual(FocusSettingsLink.line,
                       "Pause accounts during a Focus: in System Settings, open a Focus, choose Add Filter, and add Farnsworth's Pause Accounts.")
        XCTAssertEqual(FocusSettingsLink.button, "Open Focus Settings\u{2026}")
        XCTAssertEqual(FocusSettingsLink.url.absoluteString,
                       "x-apple.systempreferences:com.apple.Focus-Settings.extension")
        for text in [FocusSettingsLink.label, FocusSettingsLink.line, FocusSettingsLink.button] {
            XCTAssertFalse(text.contains("\u{2014}"), "no em-dashes in copy")
        }
    }

    private struct NeverAsked: MacContactsAccess {
        func status() -> MacContactsStatus { .notDetermined }
        func request() async -> Bool { false }
    }

    /// General (This Mac, Focus last) draws and stays inside the height the pane asks the window for,
    /// light and dark; a picture is written when FW_RENDER_DIR asks for one.
    func testGeneralPaneWithTheFocusRowFits() throws {
        for dark in [false, true] {
            let pane = GeneralSettingsPane()
            let width = SettingsView.width
            let asked = NSHostingView(rootView: pane.frame(width: width)).fittingSize.height
            let height = asked + 600
            let host = NSHostingView(rootView: pane
                .environment(\.palette, dark ? .dark : .light)
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: width, height: height))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out)
                    .appendingPathComponent(dark ? "notifications-focus-row-dark.png" : "notifications-focus-row.png"))
            }
            let scale = CGFloat(rep.pixelsWide) / width
            let base = try XCTUnwrap(rep.colorAt(x: 0, y: rep.pixelsHigh - 1)?.usingColorSpace(.deviceRGB))
            var lowest: CGFloat = 0
            for y in stride(from: rep.pixelsHigh - 1, through: 0, by: -1) {
                var found = false
                for x in 0 ..< rep.pixelsWide {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if abs(c.redComponent - base.redComponent) + abs(c.greenComponent - base.greenComponent)
                        + abs(c.blueComponent - base.blueComponent) > 0.03 { found = true; break }
                }
                if found { lowest = CGFloat(y + 1) / scale; break }
            }
            XCTAssertGreaterThan(lowest, 300, "the form did not draw (dark: \(dark))")
            XCTAssertLessThan(lowest, asked, "General runs to \(lowest)pt past its \(asked)pt (dark: \(dark))")
        }
    }
}

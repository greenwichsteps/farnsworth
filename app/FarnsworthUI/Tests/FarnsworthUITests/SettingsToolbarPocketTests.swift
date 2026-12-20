import AppKit
import SwiftUI
import XCTest
import MailStore
@testable import FarnsworthUI

/// Settings' two-column tabs must not run their scroll views up under the toolbar (founder, 2026-11-29).
/// On macOS 26 and later a scroll view that reaches under the toolbar gets its own scroll pocket there, and
/// the pocket under the pointer brightens, so with two columns the toolbar strip changed color, one column
/// at a time, as the pointer crossed it. Apple Mail's Settings starts its columns below a separator line;
/// these tabs do the same, so the strip is one surface.
@MainActor
final class SettingsToolbarPocketTests: XCTestCase {
    /// Hosts `view` the way the Settings scene does: a titled, full-size-content window with a
    /// preference-style toolbar, so the toolbar's area is outside `contentLayoutRect`.
    private func scrollViewsReachingUnderTheToolbar(_ view: some View, width: CGFloat, height: CGFloat) async throws -> [String] {
        let host = NSHostingView(rootView: view.environment(\.palette, Palette.light))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.toolbar = NSToolbar(identifier: "settings-pocket-test")
        window.toolbarStyle = .preference
        window.contentView = host
        window.setIsVisible(false)
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }

        let content = window.contentLayoutRect
        XCTAssertLessThan(content.maxY, window.frame.height, "the test window has no toolbar area to reach under")
        var reaching: [String] = []
        func walk(_ v: NSView) {
            if let scroll = v as? NSScrollView, !scroll.isHidden, scroll.frame.height > 0 {
                let r = scroll.convert(scroll.bounds, to: nil)
                if r.maxY > content.maxY + 0.5 {
                    reaching.append("\(type(of: scroll)) top \(r.maxY) above \(content.maxY)")
                }
            }
            v.subviews.forEach(walk)
        }
        walk(host)
        return reaching
    }

    func testTheSharedAccountColumnsStayBelowTheToolbar() async throws {
        let accounts = [Account(id: "a", email: "a@example.com", sortIndex: 0)]
        let columns = SettingsAccountColumns(accounts: accounts, selection: .constant("a")) {
            Form { Text("Detail") }.formStyle(.grouped)
        }
        let reaching = try await scrollViewsReachingUnderTheToolbar(
            columns, width: SettingsAccountColumns<EmptyView>.width, height: SettingsAccountColumns<EmptyView>.height)
        XCTAssertEqual(reaching, [])
    }

    func testTheAccountsPaneStaysBelowTheToolbar() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "a@example.com", sortIndex: 0))
        let m = AccountsSettingsModel(store: s, accounts: NoAccountManagement())
        await m.load()
        await m.select(id: "a")
        let reaching = try await scrollViewsReachingUnderTheToolbar(
            AccountsSettingsPane(model: m, selection: "a"),
            width: AccountsSettingsPane.width, height: AccountsSettingsPane.height)
        XCTAssertEqual(reaching, [])
    }

    /// The one-column tabs too (founder, 2026-12-01): General, Viewing and Composing drawn as the
    /// Settings window draws them. Without `belowToolbar()` their form reaches under the toolbar, and
    /// the strip tints as it scrolls.
    func testTheOneColumnTabsStayBelowTheToolbar() async throws {
        let panes: [(String, AnyView, CGFloat)] = [
            ("general", AnyView(GeneralSettingsPane().belowToolbar()), SettingsView.generalHeight),
            ("viewing", AnyView(ViewingSettingsPane(store: nil).belowToolbar()), SettingsView.viewingHeight),
        ]
        for (name, pane, height) in panes {
            let reaching = try await scrollViewsReachingUnderTheToolbar(pane, width: SettingsView.width, height: height)
            XCTAssertEqual(reaching, [], name)
        }
    }

    /// The control: the same form without the separator does reach under, so the check above can fail.
    func testAFormWithoutTheSeparatorReachesUnder() async throws {
        let reaching = try await scrollViewsReachingUnderTheToolbar(
            GeneralSettingsPane(), width: SettingsView.width, height: SettingsView.generalHeight)
        XCTAssertFalse(reaching.isEmpty)
    }
}

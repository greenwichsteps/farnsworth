import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// Screenshots for the marketing site (www/site-redesign-design.md, 2026-11-23): the real views, drawn
/// over `ShowcaseMailbox`'s sample mail, in light mode, at 2x. Off by default: every test skips unless
/// `FW_SITE_SHOTS` names a directory to write PNGs into, so the normal suite only gains skips.
///
///     FW_SITE_SHOTS=$PWD/www/web/shots swift test --package-path app/FarnsworthUI --filter SiteShotsRender
///
/// Only Settings panes (Filters, and an account's color) are drawn here (the compose shot left the site 2026-12-18). The main-window shots (inbox, labels,
/// search, accounts and the hero) are window captures of the showcase launch (ShowcaseLaunch.swift):
/// offscreen, the selected sidebar row and the toolbar do not draw as they do in a real window, and a
/// headless render never loads a web view, so it could not show an email body either.
@MainActor
final class SiteShotsRender: XCTestCase {
    private func outputDirectory() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["FW_SITE_SHOTS"], !path.isEmpty else {
            throw XCTSkip("FW_SITE_SHOTS is not set; site screenshots are written only on request")
        }
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Draws `view` in an offscreen light window at `size` and writes `<name>.png` at the screen's
    /// backing scale (2x on a Retina Mac).
    @discardableResult
    private func write<V: View>(_ view: V, size: CGSize, name: String) async throws -> URL {
        let dir = try outputDirectory()
        let host = NSHostingView(rootView: view.environment(\.palette, Palette.light))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.setIsVisible(false)
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(60)) }
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let url = dir.appendingPathComponent("\(name).png")
        try png.write(to: url)
        XCTAssertGreaterThan(rep.pixelsWide, 600, "\(name) rendered too small to use")
        return url
    }

    func testFilter() async throws {
        _ = try outputDirectory()
        let store = try MailStore()
        try await ShowcaseMailbox.seed(into: store)
        let account = ShowcaseMailbox.accountIDs[0]
        let model = FilterSettingsModel(store: store, filtering: ShowcaseFilters(), accountId: account)
        await model.load()
        try await write(FilterSettingsPane(model: model), size: CGSize(width: 640, height: 420), name: "filter")
    }

    /// The work account's page of Settings > Accounts, with its color chosen (founder, 2026-12-19: the three
    /// account cards must not all show the inbox).
    func testAccountColors() async throws {
        _ = try outputDirectory()
        let store = try MailStore()
        try await ShowcaseMailbox.seed(into: store)
        let work = ShowcaseMailbox.accountIDs[1]
        let model = AccountsSettingsModel(store: store, accounts: NoAccountManagement())
        await model.load()
        await model.select(id: work)
        let colors = AccountColors(defaults: .transient())
        colors.set(.orange, for: work)
        try await write(AccountsSettingsPane(model: model, selection: work).environment(\.accountColors, colors),
                        size: CGSize(width: AccountsSettingsPane.width, height: AccountsSettingsPane.height),
                        name: "settings-accounts")
    }

    private struct ShowcaseFilters: FilterManaging {
        func list(accountId: String) async throws -> [MailFilterSpec] {
            [MailFilterSpec(accountId: accountId, id: "f1", from: "news@example.net", addLabelIds: ["Label_reading"]),
             MailFilterSpec(accountId: accountId, id: "f2", from: "statements@example.net", addLabelIds: ["Label_receipts"]),
             MailFilterSpec(accountId: accountId, id: "f3", from: "teo.kirkham@example.com", addLabelIds: ["Label_family"])]
        }
        func create(_ filter: MailFilterSpec, accountId: String) async throws {}
        func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws {}
        func delete(id: String, accountId: String) async throws {}
    }
}

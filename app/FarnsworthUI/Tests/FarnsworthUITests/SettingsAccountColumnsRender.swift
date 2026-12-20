import XCTest
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// The Settings account list beside a form, so their row heights can be compared (founder, 2026-11-10).
/// A picture, not a check: it runs only when `FW_RENDER_DIR` asks for one.
@MainActor
final class SettingsAccountColumnsRender: XCTestCase {
    func testRenderTheListBesideAForm() throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        let accounts = [Account(id: "a", email: "lee@greystoneco.example", sortIndex: 0),
                        Account(id: "b", email: "pat_quinn@gmail.com", sortIndex: 1),
                        Account(id: "c", email: "hello@example.com", sortIndex: 2, nickname: "Work")]
        for (name, look) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let view = SettingsAccountColumns(accounts: accounts, selection: .constant("a")) {
                Form {
                    Toggle("A setting", isOn: .constant(true))
                    Picker("Another setting", selection: .constant(1)) { Text("One").tag(1) }
                    Toggle("A third setting", isOn: .constant(false))
                }
                .formStyle(.grouped)
            }
            .frame(width: SettingsAccountColumns<EmptyView>.width, height: 300)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(origin: .zero, size: CGSize(width: SettingsAccountColumns<EmptyView>.width, height: 300))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("settings-account-list-\(name).png"))
        }
    }
}

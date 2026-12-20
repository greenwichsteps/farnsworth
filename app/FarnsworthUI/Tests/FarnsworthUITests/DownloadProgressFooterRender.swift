import XCTest
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// The sidebar's download line, drawn at the foot of a sidebar-width column in both appearances. A
/// picture, not a check: it runs only when `FW_RENDER_DIR` asks for one.
@MainActor
final class DownloadProgressFooterRender: XCTestCase {
    func testRender() throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        let accounts = [Account(id: "a", email: "lee@example.com", sortIndex: 0)]
        for (name, palette, look) in [("light", Palette.light, NSAppearance.Name.aqua), ("dark", Palette.dark, .darkAqua)] {
            let column = VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(["Inbox", "Starred", "Sent", "Drafts", "All Mail", "Junk E-mail", "Notes", "Saved"], id: \.self) {
                        Label($0, systemImage: "tray").font(.system(size: 13))
                    }
                }
                .padding(.leading, MailboxColumns.sidebarContentLeading).padding(.top, 12)
                Spacer(minLength: 20)
                DownloadProgressFooter(progress: ["a": BackfillProgress(done: 26_560, total: 135_000)],
                                       accounts: accounts, leadingInset: MailboxColumns.sidebarContentLeading)
            }
            .frame(width: 220, height: 330)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.palette, palette)
            let host = NSHostingView(rootView: column)
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(x: 0, y: 0, width: 220, height: 330)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("download-footer-\(name).png"))
        }
    }
}

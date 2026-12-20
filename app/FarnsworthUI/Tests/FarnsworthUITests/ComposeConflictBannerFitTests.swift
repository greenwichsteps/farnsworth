import XCTest
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// The draft-changed-in-Gmail banner (GRE-198), its error line included, fits the compose window at its
/// 520 pt minimum width, in both appearances. `FW_RENDER_DIR` saves what was measured.
@MainActor
final class ComposeConflictBannerFitTests: XCTestCase {
    private func conflicted() async throws -> ComposeModel {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        let c = ComposeModelTests.FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a-rather-long-recipient-address@example-company.com"), store: s, composing: c)
        m.subject = "Quarterly numbers"
        m.body = NSAttributedString(string: "mine")
        await m.saveDraftNow()
        c.editedInGmail("draft-1")
        m.body = NSAttributedString(string: "mine, more")
        await m.saveDraftNow()
        c.adoptThrows = true
        await m.useGmailVersion()   // fails: the error line shows too
        XCTAssertNotNil(m.draftConflict)
        XCTAssertNotNil(m.draftConflictError)
        return m
    }

    func testTheBannerFitsTheNarrowestWindow() async throws {
        let model = try await conflicted()
        for (name, palette, look) in [("light", Palette.light, NSAppearance.Name.aqua), ("dark", Palette.dark, .darkAqua)] {
            let width: CGFloat = 520, slack: CGFloat = 300
            let framed = HStack(spacing: 0) {
                ComposeWindow(model: model).environment(\.palette, palette).frame(width: width, height: 600)
                Spacer(minLength: 0)
            }
            .frame(width: width + slack, height: 600, alignment: .leading)
            let host = NSHostingView(rootView: framed)
            host.appearance = NSAppearance(named: look)   // as the app sets it, so controls match the palette
            host.frame = NSRect(x: 0, y: 0, width: width + slack, height: 600)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let from = Int((width + 2) * CGFloat(rep.pixelsWide) / host.bounds.width)
            var ink = 0
            for y in 0 ..< rep.pixelsHigh {
                for x in from ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { ink += 1 }
            }
            XCTAssertEqual(ink, 0, "the conflict banner draws past the 520 pt minimum (\(name))")
            if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"],
               let crop = rep.cgImage?.cropping(to: CGRect(x: 0, y: 0, width: from, height: rep.pixelsHigh)) {
                try NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: out).appendingPathComponent("compose-conflict-520-\(name).png"))
            }
        }
    }
}

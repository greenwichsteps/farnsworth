import XCTest
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// GRE-293: the over-the-limit line in the compose window fits its 520 pt minimum width in both
/// appearances, with Send dimmed beside it. `FW_RENDER_DIR` saves what was measured.
@MainActor
final class ComposeSizeNoticeRenderTests: XCTestCase {
    func testTheNoticeFitsTheNarrowestWindow() async throws {
        let m = await ComposeModel(intent: .new(to: "someone@example.com"), store: try MailStore(),
                                   composing: ComposeModelTests.FakeComposing())
        m.subject = "The video"
        m.body = NSAttributedString(string: "Here it is.")
        m.addAttachments([ComposeAttachment(filename: "Holiday video.mov", mimeType: "video/quicktime", data: Data(count: 19_000_000)),
                          ComposeAttachment(filename: "Photos.zip", mimeType: "application/zip", data: Data(count: 7_000_000))])
        m.autosaveTask?.cancel()
        XCTAssertFalse(m.canSend)
        let notice = try XCTUnwrap(m.attachmentSizeNotice)
        XCTAssertTrue(notice.hasPrefix("The attachments come to 26 MB"), notice)

        for (name, palette, look) in [("light", Palette.light, NSAppearance.Name.aqua), ("dark", Palette.dark, .darkAqua)] {
            let width: CGFloat = 520, slack: CGFloat = 300, height: CGFloat = 520
            let framed = HStack(spacing: 0) {
                ComposeWindow(model: m).environment(\.palette, palette).frame(width: width, height: height)
                Spacer(minLength: 0)
            }
            .frame(width: width + slack, height: height, alignment: .leading)
            let host = NSHostingView(rootView: framed)
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(x: 0, y: 0, width: width + slack, height: height)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let from = Int((width + 2) * CGFloat(rep.pixelsWide) / host.bounds.width)
            var ink = 0
            for y in 0 ..< rep.pixelsHigh {
                for x in from ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { ink += 1 }
            }
            XCTAssertEqual(ink, 0, "the size notice draws past the 520 pt minimum (\(name))")
            if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"],
               let crop = rep.cgImage?.cropping(to: CGRect(x: 0, y: 0, width: from, height: rep.pixelsHigh)) {
                try NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: out).appendingPathComponent("gre-293-compose-over-limit-\(name).png"))
            }
        }
    }
}

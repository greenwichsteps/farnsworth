import XCTest
import SwiftUI
@testable import FarnsworthUI

/// The subject with Expand/Collapse All, one and two lines, so the button's centring on the first line can
/// be seen (founder, 2026-11-28). A picture, not a check: it runs only when `FW_RENDER_DIR` asks for one.
@MainActor
final class ConversationHeaderRender: XCTestCase {
    func testRenderHeader() throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        let palette = Palette.light
        let view = VStack(alignment: .leading, spacing: 24) {
            ForEach(["Lunch Friday?", "2,000+ wines up to 20% off, online *and* in the shop"], id: \.self) { subject in
                ConversationHeader(subject: subject, chips: [], allExpanded: true, showsExpandAll: true,
                                   onRemoveChip: { _ in }, onToggleAll: {})
                    .frame(width: 420)
                    .background(Color.yellow.opacity(0.15))
            }
        }
        .padding(20)
        .background(palette.surface.color)
        .environment(\.palette, palette)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: out).appendingPathComponent("conversation-header.png"))
    }
}

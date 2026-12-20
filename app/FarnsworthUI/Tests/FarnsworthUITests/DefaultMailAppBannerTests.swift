import XCTest
import SwiftUI
@testable import FarnsworthUI

/// GRE-538: the reading pane says when this copy is not the default email app, until made default or closed.
@MainActor
final class DefaultMailAppBannerTests: XCTestCase {
    func testShownOnlyWhenOfferedNotDefaultAndNotClosed() {
        XCTAssertTrue(DefaultMailAppBanner.isShown(offers: true, isDefault: false, dismissed: false))
        XCTAssertFalse(DefaultMailAppBanner.isShown(offers: true, isDefault: true, dismissed: false), "already the default")
        XCTAssertFalse(DefaultMailAppBanner.isShown(offers: true, isDefault: false, dismissed: true), "closed for good")
        XCTAssertFalse(DefaultMailAppBanner.isShown(offers: false, isDefault: false, dismissed: false),
                       "only the app target offers it, so view tests in the test runner render no banner")
    }

    /// About Farnsworth, Chrome's pattern, never naming the app that has links now (founder, 2026-11-02).
    func testTheWordingIsAboutFarnsworth() {
        XCTAssertEqual(DefaultMailAppBar.message, "Farnsworth isn't your default email app.")
        XCTAssertEqual(DefaultMailAppBar.action, "Set as Default")
    }

    /// At the pane's narrowest (`MailboxColumns.detailMin`), the bar wraps instead of drawing past the
    /// pane's edge: ink beyond the frame means it overflowed.
    func testTheBarFitsTheNarrowestPane() throws {
        let width = MailboxColumns.detailMin, slack: CGFloat = 300
        let bar = DefaultMailAppBar(onMakeDefault: {}, onDismiss: {})
            .environment(\.palette, .light)
        let framed = HStack(spacing: 0) { bar.frame(width: width); Spacer(minLength: 0) }
            .frame(width: width + slack, alignment: .leading)
        let host = NSHostingView(rootView: framed)
        host.frame = NSRect(x: 0, y: 0, width: width + slack, height: max(host.fittingSize.height, 1))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let from = Int((width + 2) * CGFloat(rep.pixelsWide) / host.bounds.width)
        var ink = 0
        for y in 0 ..< rep.pixelsHigh {
            for x in from ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { ink += 1 }
        }
        XCTAssertEqual(ink, 0, "the banner draws past a \(width) pt pane")
        XCTAssertGreaterThan(host.fittingSize.height, 40, "at this width the line and the button wrap onto two rows")
        if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"],
           let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: out).appendingPathComponent("default-mail-banner.png"))
        }
    }
}

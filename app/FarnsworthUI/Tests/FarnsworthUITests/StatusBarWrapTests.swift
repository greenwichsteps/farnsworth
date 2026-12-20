import XCTest
import SwiftUI
@testable import FarnsworthUI

/// The status bar's line wraps where it does not fit beside its button, rather than truncating to
/// nothing (founder, 2026-11-02: "Sign in again to ..." was cut off unless the window was very wide).
@MainActor
final class StatusBarWrapTests: XCTestCase {
    private let signIn = StatusAction(title: "Sign In…", message: "Sign in again to lee.alex.long@greystoneco.example.") {}

    private func height(width: CGFloat, line: String, button: StatusAction?) -> CGFloat {
        let view = MailboxStatusBarContent(line: line, button: button, leadingInset: 16)
            .frame(width: width)
            .environment(\.palette, Palette.light)
        let host = NSHostingView(rootView: view)
        return host.fittingSize.height
    }

    func testOneLineWhereItFits() {
        XCTAssertEqual(height(width: 900, line: signIn.message, button: signIn), Space.s6, accuracy: 0.5)
        XCTAssertEqual(height(width: 220, line: "Archived", button: nil), Space.s6, accuracy: 0.5,
                       "a short confirmation keeps the bar's height")
    }

    /// The sidebar's width: the sentence and the button do not fit on one line, so the bar grows.
    func testTheSignInLineWrapsAtSidebarWidth() {
        let narrow = height(width: 220, line: signIn.message, button: signIn)
        XCTAssertGreaterThan(narrow, Space.s6 + 10, "the line and the button should stack and wrap")
    }

    /// Without a button too: a long failure line wraps instead of truncating.
    func testALongLineWithoutAButtonWraps() {
        let narrow = height(width: 160, line: "Could not sync lee.alex.long@greystoneco.example.", button: nil)
        XCTAssertGreaterThan(narrow, Space.s6)
    }

    // MARK: GRE-549 Undo Send, prominent

    private let undo = StatusAction(title: "Undo Send", message: "Message sent.", prominent: true) {}

    /// The bar's usual height (founder: the larger first version was "way too large"); prominent by
    /// colour and weight instead.
    func testUndoSendKeepsTheBarsHeight() {
        XCTAssertEqual(height(width: 220, line: undo.message, button: undo), Space.s6, accuracy: 0.5)
        if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
            for (name, palette) in [("light", Palette.light), ("dark", Palette.dark)] {
                let view = VStack(spacing: 0) {
                    Divider()
                    MailboxStatusBarContent(line: undo.message, button: undo, leadingInset: 16)
                }
                .background(palette.surface.color).frame(width: 220).environment(\.palette, palette)
                let host = NSHostingView(rootView: view)
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                host.layoutSubtreeIfNeeded()
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: out).appendingPathComponent("undo-send-\(name).png"))
                }
            }
        }
    }

    /// It fits the narrowest sidebar, and the message list column it moves to without one.
    func testUndoSendFitsTheNarrowestColumn() {
        let view = MailboxStatusBarContent(line: undo.message, button: undo, leadingInset: 16)
            .environment(\.palette, Palette.light)
        XCTAssertLessThanOrEqual(NSHostingView(rootView: view).fittingSize.width, 180)
    }

    /// A fresher line during the hold (an archive) is still said, above the control.
    func testAFresherLineShowsAboveUndoSend() {
        let alone = height(width: 220, line: undo.message, button: undo)
        let both = height(width: 220, line: "Archived", button: undo)
        XCTAssertGreaterThan(both, alone)
    }

    // MARK: Centred, at the sidebar's size (founder, 2026-11-04)

    /// The ink's margins either side, in points, of `line` drawn at `width`.
    private func inkMargins(_ line: String, button: StatusAction? = nil, width: CGFloat) throws -> (CGFloat, CGFloat) {
        let view = MailboxStatusBarContent(line: line, button: button, leadingInset: 16)
            .frame(width: width).background(Color.white).environment(\.palette, Palette.light)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        var lo = rep.pixelsWide, hi = -1
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), c.alphaComponent > 0.5,
                      (c.redComponent + c.greenComponent + c.blueComponent) / 3 < 0.85 else { continue }
                lo = min(lo, x); hi = max(hi, x)
            }
        }
        XCTAssertGreaterThanOrEqual(hi, lo, "nothing was drawn")
        let scale = CGFloat(rep.pixelsWide) / width
        return (CGFloat(lo) / scale, CGFloat(rep.pixelsWide - 1 - hi) / scale)
    }

    func testTheLineIsCentred() throws {
        let (left, right) = try inkMargins("Archived", width: 220)
        XCTAssertEqual(left, right, accuracy: 2, "Archived sits \(left) pt from the left, \(right) from the right")
        XCTAssertGreaterThan(left, 40, "a short line is not at the edge")
    }

    func testALineWithItsButtonIsCentredAsOne() throws {
        let (left, right) = try inkMargins(signIn.message, button: signIn, width: 900)
        XCTAssertEqual(left, right, accuracy: 2)
    }

    func testItIsTheSidebarsSize() {
        XCTAssertEqual(MailboxStatusBarContent.fontSize, 13)
    }
}

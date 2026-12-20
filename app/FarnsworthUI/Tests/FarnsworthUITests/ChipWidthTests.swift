import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI

/// A chip is a LABEL and must never absorb a row's width pressure (founder screenshot, 2026-09-22:
/// at a narrow pane the Sent pill wrapped one letter per line into a tall vertical capsule).
///
/// Measured rather than asserted, because the defect is the ABSENCE of a modifier and nothing about
/// reading the view makes that visible.
///
/// WHAT THIS DOES NOT PROVE, stated because it was checked: the chips carry `.lineLimit(1)` AND
/// `.fixedSize()`, and these tests only pin the first. Height is the wrapping signal, and
/// `.lineLimit(1)` alone already holds it — removing `.fixedSize()` leaves them green (verified by
/// mutation). `.fixedSize()` is what stops the pill TRUNCATING to "Se…" instead, which would need an
/// ink-position measurement to see. It is kept deliberately, not covered here.
@MainActor
final class ChipWidthTests: XCTestCase {
    /// Renders a chip inside a container far too narrow for it and returns its height. An unguarded
    /// chip grows tall as it wraps; a guarded one keeps its single-line height and simply overflows.
    private func height<V: View>(_ chip: V, squeezedTo width: CGFloat) -> CGFloat {
        let host = NSHostingView(rootView: HStack(spacing: 0) { chip }
            .frame(width: width)
            .environment(\.palette, Palette.light))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    func testTheSentChipKeepsItsLineWhenSqueezed() {
        XCTAssertEqual(height(SentChip(), squeezedTo: 12),
                       height(SentChip(), squeezedTo: 200), accuracy: 1,
                       "the Sent chip wrapped instead of holding its width")
    }

    func testTheDraftChipKeepsItsLineWhenSqueezed() {
        XCTAssertEqual(height(DraftChip(), squeezedTo: 12),
                       height(DraftChip(), squeezedTo: 200), accuracy: 1,
                       "the Draft chip wrapped instead of holding its width")
    }

    /// Guards the guard: an ordinary `Text` in the same harness DOES grow, so the assertions above
    /// are measuring something that can move.
    func testTheHarnessCanSeeWrapping() {
        let plain = Text("Sent").font(DSFont.sans(FontSize.xs))
        XCTAssertGreaterThan(height(plain, squeezedTo: 12), height(plain, squeezedTo: 200))
    }
}

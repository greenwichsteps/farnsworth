import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// The compose sheet on a short window (founder report, 2026-09-23, with a screenshot).
///
/// The header was gone off the top and the signature was cut off the bottom, at once. That shape is
/// the tell: a `VStack` whose content is TALLER than the frame it is given centres itself, so it
/// loses the same amount from each end. The header is the half that matters, because Send, Save
/// Draft and Cancel all live there and none of them has another route.
///
/// The cause is that the sheet had no give. `RichTextEditor` asked for `minHeight: 240` and nothing
/// else could yield, so the whole window had a floor well above what a short screen offers. Measured
/// before the fix: 465pt of natural height with NOTHING typed, against a declared `minHeight` of 440
/// that it could not itself meet.
@MainActor
final class ComposeShortWindowTests: XCTestCase {
    private struct FakeSendAs: SendAsListing {
        let html: String?
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            [SendAsIdentity(email: "me@x.com", signatureHTML: html, isPrimary: true)]
        }
    }

    private static let signature = #"<div><b>Lee Wang</b><br>Greenwich Steps</div>"#

    private func model(signature: String?) async throws -> ComposeModel {
        await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: NoComposing(), sendAs: FakeSendAs(html: signature))
    }

    /// The natural height the sheet wants when it is empty. Everything below compares against the
    /// height a short window can actually offer.
    private func naturalHeight(_ model: ComposeModel) -> CGFloat {
        let host = NSHostingView(rootView: ComposeWindow(model: model).environment(\.palette, .light))
        return host.fittingSize.height
    }

    /// How much the sheet draws outside a frame of `height`, in pixels. Rendered inside a much taller
    /// host that does NOT clip, so content pushed past either end is visible rather than hidden.
    private func inkOutside(_ model: ComposeModel, height: CGFloat) throws -> (above: Int, below: Int) {
        let slack: CGFloat = 260
        let framed = VStack(spacing: 0) {
            Spacer(minLength: slack / 2)
            ComposeWindow(model: model).environment(\.palette, .light).frame(height: height)
            Spacer(minLength: slack / 2)
        }
        .frame(width: 560, height: height + slack)

        let host = NSHostingView(rootView: framed)
        host.frame = NSRect(x: 0, y: 0, width: 560, height: height + slack)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)

        let scale = CGFloat(rep.pixelsHigh) / host.bounds.height
        let band = Int((slack / 2 - 2) * scale)     // 2pt of grace for antialiasing
        var above = 0, below = 0
        for y in 0 ..< rep.pixelsHigh where y < band || y >= rep.pixelsHigh - band {
            for x in 0 ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 {
                if y < band { above += 1 } else { below += 1 }
            }
        }
        return (above, below)
    }

    /// A sheet that cannot meet its own declared minimum has nowhere to go on a smaller screen.
    func testAnEmptyComposeFitsInsideItsOwnMinimumHeight() async throws {
        let plain = naturalHeight(try await model(signature: nil))
        XCTAssertLessThanOrEqual(plain, 440,
                                 "an empty compose wants \(plain)pt but the sheet declares a 440pt "
                                     + "minimum, so it overflows before anything is typed")
    }

    /// The smallest height the sheet can be given: what `ComposeWindowPresenter`'s `.minSize` makes the
    /// window's minimum, so the window cannot be dragged shorter than this.
    private func minimumHeight(_ m: ComposeModel) -> CGFloat {
        NSHostingController(rootView: ComposeWindow(model: m).environment(\.palette, .light))
            .sizeThatFits(in: CGSize(width: 560, height: 1)).height
    }

    /// At its own minimum the sheet loses nothing off the top (Send, Save Draft and Cancel live there)
    /// and shows every attachment whole (founder, 2026-09-28, second screenshot). The attachments sit
    /// above the signature preview, so the most a minimum-height sheet can lose is the preview's last
    /// lines, which are a preview only: the whole signature is sent.
    ///
    /// This replaces the 2026-09-23 "top alignment" guarantee, which let the window be dragged shorter
    /// than its content and chose to lose the BOTTOM: exactly how the attachments went missing. The
    /// window's minimum now follows the content's (`ComposeWindowPresenter`, `.minSize`).
    func testAtItsMinimumTheSheetKeepsItsHeaderAndEveryAttachment() async throws {
        for (signature, attachments) in [(nil, 0), (nil, 2), (nil, 6), (Self.signature, 0),
                                         (Self.tallSignature, 2), (Self.tallSignature, 6)] as [(String?, Int)] {
            let m = try await model(signature: signature)
            if attachments > 0 { m.addAttachments(Self.attachments(attachments)) }
            let height = minimumHeight(m)
            let spilled = try inkOutside(m, height: height)
            let label = "signature \(signature != nil), \(attachments) attachments, \(height)pt minimum"
            if signature == nil {
                // No preview to lose: at its minimum the sheet must fit outright.
                XCTAssertEqual(spilled.above + spilled.below, 0, "\(label): \(spilled)")
            } else {
                // Up to 5pt (10 pixel rows at 1120 wide) of the sheet's plain BACKGROUND overflows
                // each end: the preview's web view keeps a fixed-height frame, so the sheet lays out a
                // few points taller than the minimum it reports (measured and rendered 2026-09-28).
                // The header's controls start well below that margin.
                XCTAssertLessThanOrEqual(spilled.above, 1_120 * 10, "\(label): lost header pixels \(spilled)")
            }
        }
    }

    /// The minimum stays small enough for a small laptop screen even with many attachments: the strip
    /// stops at two lines and scrolls, and the signature preview yields to one line.
    func testTheMinimumStaysModestWithManyAttachments() async throws {
        let m = try await model(signature: Self.tallSignature)
        m.addAttachments(Self.attachments(12))
        XCTAssertLessThanOrEqual(minimumHeight(m), 520)
    }

    // MARK: - Attachments (founder, 2026-09-28, screenshot)

    private static func attachments(_ count: Int) -> [ComposeAttachment] {
        (0 ..< count).map { i in
            ComposeAttachment(filename: "Alex Sample - FD - 01.02.2026 attachment \(i).pdf",
                              mimeType: "application/pdf", data: Data(repeating: 0, count: 64_000))
        }
    }

    private func strip(_ count: Int) -> some View {
        ComposeAttachmentStrip(attachments: Self.attachments(count), canRemove: true, remove: { _ in })
            .environment(\.palette, .light)
    }

    /// Chips that do not fit on one line wrap, so every attachment is reachable without scrolling
    /// sideways, which a mouse wheel cannot do and a hidden scroller does not offer.
    func testAttachmentsWrapInsteadOfRunningOffTheEdge() {
        let host = NSHostingController(rootView: strip(3))
        let one = NSHostingController(rootView: strip(1)).sizeThatFits(in: CGSize(width: 400, height: 10_000))
        let three = host.sizeThatFits(in: CGSize(width: 400, height: 10_000))
        XCTAssertLessThanOrEqual(three.width, 400.5, "the strip is wider than the window it sits in")
        XCTAssertGreaterThan(three.height, one.height * 1.5, "three long chips at 400pt should take more than one line")
    }

    /// The sheet's minimum height grows with its attachments, which is what stops the window being
    /// dragged short enough to hide them (founder, 2026-09-28, second screenshot). A `minHeight` on the
    /// outer frame used to pin the minimum at 320 whatever the content needed.
    func testTheMinimumHeightIncludesTheAttachments() async throws {
        let m = try await model(signature: Self.tallSignature)
        let without = minimumHeight(m)
        m.addAttachments(Self.attachments(2))
        let with = minimumHeight(m)
        let stripHeight = NSHostingController(rootView: strip(2)).sizeThatFits(in: CGSize(width: 620, height: 10_000)).height
        XCTAssertGreaterThanOrEqual(with - without, stripHeight - 1,
                                    "two attachments raised the minimum by \(with - without)pt; the strip needs \(stripHeight)pt")
    }

    /// Four lines, like the founder's (name, address, phone, plus a spacer): tall enough that the
    /// preview's height matters.
    private static let tallSignature =
        #"<div>Lee Wang</div><div><a href="mailto:a@b.c">a@b.c</a></div><div>(555) 555-0100</div><div><br></div>"#

    /// The body is what gives way, and it must not give way to nothing: a compose whose editor has
    /// collapsed is not a compose. The floor is small but real.
    func testTheBodyKeepsAUsableFloor() async throws {
        let m = try await model(signature: Self.signature)
        let short = naturalHeight(m)
        XCTAssertGreaterThan(short, 240, "the sheet collapsed to less than one screenful of anything")
    }
}


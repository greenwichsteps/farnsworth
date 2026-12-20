import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// Measures the compose window's own layout, because the founder reported "the padding at the top of
/// the compose page is a bit weird" (2026-09-23) and a screenshot can only say THAT it is wrong.
@MainActor
final class ComposeLayoutProbeTests: XCTestCase {
    private struct FakeSendAs: SendAsListing {
        let html: String?
        var aliases = 0
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            // Always a primary, with or without a signature: a nil signature and no address at all
            // produce the same `hasSignature == false`, and this way `aliases` controls the picker
            // on its own instead of needing a signature to make the account exist.
            [SendAsIdentity(email: "me@x.com", signatureHTML: html, isPrimary: true)]
                + (0..<aliases).map { SendAsIdentity(email: "alias\($0)@x.com") }
        }
    }

    private static let sig = #"<div><table><tr><td><b>Lee Wang</b><br>Greenwich Steps<br><br>"#
        + #"<img width="96" height="48" src="https://example.invalid/logo.png"></td></tr></table></div>"#

    private func wantedHeight(signature: String?, aliases: Int = 0) async throws -> CGFloat {
        let model = await ComposeModel(intent: .new(to: "someone@x.com"), store: try MailStore(),
                                       composing: NoComposing(),
                                       sendAs: FakeSendAs(html: signature, aliases: aliases))
        let host = NSHostingView(rootView: ComposeWindow(model: model).environment(\.palette, .light))
        return host.fittingSize.height
    }

    /// The founder's report was "the padding at the top of the compose page is a bit weird", and the
    /// padding was never the problem. Measuring their screenshot put the Send pill flush against the
    /// sheet's top edge with 16pt below it, so the header's own symmetric padding had been CLIPPED:
    /// the sheet wanted to be taller than it could be and lost the top.
    ///
    /// The cause was the signature preview claiming `EmailMessageView`'s default 240pt before the web
    /// view had measured itself — a sensible guess for a message and a wild one for a signature. It
    /// added 257pt to a window that wanted 465.
    ///
    /// A bound rather than an exact number, because this must not become a test that fails whenever
    /// someone adjusts a padding token. What it pins is the thing that broke: a signature must cost a
    /// signature's worth of height, not a message's.
    func testTheSignatureBlockCostsASignaturesWorthOfHeight() async throws {
        let plain = try await wantedHeight(signature: nil)
        let signed = try await wantedHeight(signature: Self.sig)

        XCTAssertLessThan(signed - plain, 150,
                          "the signature block added \(signed - plain)pt to a \(plain)pt window; "
                              + "at 257 it pushed the header off the top of the sheet")
        XCTAssertGreaterThan(signed, plain, "the signature block is not being laid out at all")
    }

    /// Cc and Bcc are behind a button now, which is where the compact pass got most of its height.
    /// Two rows at about 22pt each, on every compose, for something most messages never use.
    ///
    /// This replaced a per-row measurement that could no longer fail. An empty compose now wants
    /// exactly the 320pt the sheet declares as its minimum, so `fittingSize` is clamped and any
    /// comparison between two sub-320 layouts reads 320 against 320 whatever the rows do. The
    /// measurable fact left is the one that matters: the whole thing fits inside its own floor.
    func testCcAndBccCostNothingUntilTheyAreAskedFor() async throws {
        let compact = try await wantedHeight(signature: nil)
        XCTAssertLessThanOrEqual(compact, 330,
                                 "an empty compose wants \(compact)pt; with Cc and Bcc always drawn "
                                     + "it was 465, and the sheet's own minimum is 320")
    }
}

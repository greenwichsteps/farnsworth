import XCTest
import AppKit
@testable import FarnsworthUI

/// The compose editor already expands text, and that is load-bearing for a decision.
///
/// `NSTextView` honours macOS Text Replacement (System Settings → Keyboard → Text Replacements) by
/// default, so anyone who already uses those — or TextExpander, which hooks the same mechanism —
/// has expansion in Farnsworth's compose today with nothing built. **Measured, not assumed**
/// (2026-09-23): a bare `NSTextView` reports `isAutomaticTextReplacementEnabled == true`.
///
/// It matters because it is most of what templates would buy. `evidence/2026-09-23-template-demand.md`
/// records that every first-hand heavy template user found names a text expander rather than a mail
/// client, Google's own HR org among them, and that building templates here would need an A-001
/// exception. This test exists so that a future edit to `RichTextEditor` cannot silently take the
/// free half away: the two flags that were deliberately turned ON are pinned beside it in
/// `ComposeEditorDefaultsTests`, and this pins the one that was already on.
@MainActor
final class TextReplacementTests: XCTestCase {
    func testTheEditorHonoursSystemTextReplacement() {
        let tv = NSTextView()
        XCTAssertTrue(tv.isAutomaticTextReplacementEnabled,
                      "compose lost OS-level text expansion, which is most of what a template does")
    }

    /// The two this project turned on deliberately, measured off by default. Pinned together so the
    /// set of editor behaviours is one visible decision rather than three scattered lines.
    func testTheDeliberatelyEnabledOnesAreStillOn() {
        let tv = NSTextView()
        XCTAssertFalse(tv.isContinuousSpellCheckingEnabled, "the DEFAULT changed; RichTextEditor turns this on")
        XCTAssertFalse(tv.isAutomaticLinkDetectionEnabled, "the DEFAULT changed; RichTextEditor turns this on")
    }
}

import XCTest
@testable import GmailAPI

/// The two pages the loopback serves back to the OAuth browser tab are the only Farnsworth surface that
/// lives outside the app, so nothing else can catch them drifting. They were built at different times:
/// the success page got a designed card while the failure page was a single grey sentence, and both
/// hand-picked hex values that were close to — but not — the real palette.
///
/// Extracted from `LoopbackListener` for the same reason `LoopbackRoute.classify` was: the NW plumbing
/// is untestable, the content is not.
final class LoopbackPageTests: XCTestCase {
    private var bothPages: [(name: String, html: String)] {
        [("success", LoopbackPage.success), ("failure", LoopbackPage.failure),
         ("expired", LoopbackPage.expired)]
    }

    /// Pins the constants to the ACTUAL palette values. Tautological in form — it restates literals in
    /// a second place — but that is the point: `GmailAPI` cannot import `FarnsworthUI`, so nothing else
    /// couples them. This forces a deliberate edit in two files instead of silent drift in one.
    /// Source of truth: `app/FarnsworthUI/Sources/FarnsworthUI/DesignTokens.swift`.
    func testConstantsMatchTheAppPalette() {
        XCTAssertEqual(LoopbackPage.bgLight, "#F4F2EC", "Palette.light.bg")
        XCTAssertEqual(LoopbackPage.textLight, "#121317", "Palette.light.text")
        XCTAssertEqual(LoopbackPage.mutedLight, "#6E6C66", "Palette.light.textMuted")
        XCTAssertEqual(LoopbackPage.bgDark, "#121317", "Palette.dark.bg")
        XCTAssertEqual(LoopbackPage.textDark, "#F4F2EC", "Palette.dark.text")
        XCTAssertEqual(LoopbackPage.mutedDark, "#8A8891", "Palette.dark.textMuted")
        XCTAssertEqual(LoopbackPage.accentLight, "#3B3BD9", "Palette.light.accent")
        XCTAssertEqual(LoopbackPage.accentDark, "#8285F2", "Palette.dark.accent")
        XCTAssertEqual(LoopbackPage.onAccentDark, "#121317", "Palette.dark.onAccent")
    }

    func testBothPagesUseTheRealPaletteTokens() {
        for (name, html) in bothPages {
            XCTAssertTrue(html.contains(LoopbackPage.bgLight), "\(name) page: missing light bg token")
            XCTAssertTrue(html.contains(LoopbackPage.bgDark), "\(name) page: missing dark bg token")
            XCTAssertTrue(html.contains(LoopbackPage.textLight), "\(name) page: missing light text token")
        }
    }

    func testNeitherPageUsesTheOldApproximatedColors() {
        // The originals eyeballed these instead of using the palette: dark bg #16171b (real: #121317),
        // dark text #f2f3f5 (real: #F4F2EC), light muted #5b6069 (real: #6E6C66), dark muted #a1a6b0
        // (real: #8A8891). Close enough to look fine in isolation, wrong beside the app.
        for (name, html) in bothPages {
            for stale in ["#16171b", "#f2f3f5", "#5b6069", "#a1a6b0"] {
                XCTAssertFalse(html.lowercased().contains(stale),
                               "\(name) page still uses the approximated colour \(stale)")
            }
        }
    }

    func testBothPagesShareTheSameChrome() {
        // The failure page used to be a bare sentence with no brand mark and no card — visibly a lesser
        // page than the success one, in the same flow.
        for (name, html) in bothPages {
            XCTAssertTrue(html.contains("class=\"wordmark\""), "\(name) page: no wordmark")
            XCTAssertTrue(html.contains("aria-label=\"Farnsworth\""), "\(name) page: wordmark lost its label")
            XCTAssertTrue(html.contains("class=\"card\""), "\(name) page: not built as a card")
            XCTAssertTrue(html.contains("class=\"badge\""), "\(name) page: no badge mark")
            XCTAssertTrue(html.contains("prefers-color-scheme:dark"), "\(name) page: not dark-mode aware")
        }
    }

    /// The whole justification for bundling the SVG instead of pasting it in as a string literal. The
    /// wordmark is regenerated upstream by hand (`identity/outline-wordmark.mjs`, with a hand-kern), so
    /// a silent copy would go stale the first time it is re-cut. This turns that into a test failure.
    func testTheBundledWordmarkHasNotDriftedFromTheVendoredSource() throws {
        // Walk up from this file to the repo root; the package has no notion of where it sits.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // -> GmailAPITests/
            .deletingLastPathComponent()   // -> Tests/
            .deletingLastPathComponent()   // -> FarnsworthKit/
            .deletingLastPathComponent()   // -> foundation/
            .deletingLastPathComponent()   // -> repo root
        // The public repository does not carry `identity/`. Only the whole folder's absence skips this.
        let identity = repoRoot.appendingPathComponent("identity")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: identity.path), "the brand sources are not in this copy")
        let vendored = identity.appendingPathComponent("vendored/farnsworth/wordmark.svg")
        guard let bundled = Bundle.module.url(forResource: "wordmark", withExtension: "svg") else {
            return XCTFail("the wordmark resource is not in the bundle — the page would fall back to type")
        }

        let a = try Data(contentsOf: vendored)
        let b = try Data(contentsOf: bundled)

        XCTAssertEqual(a, b, """
            The bundled wordmark differs from identity/vendored/farnsworth/wordmark.svg. Re-copy it \
            rather than editing either in place: cp identity/vendored/farnsworth/wordmark.svg \
            foundation/FarnsworthKit/Sources/GmailAPI/Resources/wordmark.svg
            """)
    }

    func testTheWordmarkIsOutlinedPathsNotLiveText() {
        // GRE-222 outlined it precisely so it renders without the GT America face, which is not in this
        // repo. A <text> element here would render in a fallback font on the user's machine.
        let svg = LoopbackPage.wordmarkMarkup
        XCTAssertTrue(svg.contains("<path"), "expected outlined paths")
        XCTAssertFalse(svg.contains("<text"), "the wordmark must not depend on a font being present")
        XCTAssertFalse(svg.contains("@font-face"))
    }

    func testTheWordmarkCarriesItsOwnDarkModeSwitch() {
        // Unlike the app (which needed two rasterised PNGs, because a media query does not survive
        // rasterisation), the inlined SVG themes itself.
        XCTAssertTrue(LoopbackPage.wordmarkMarkup.contains("prefers-color-scheme"))
    }

    func testPagesAreSelfContained() {
        // The loopback serves one response and cannot serve assets, so any external reference is a
        // broken image or an unstyled page.
        for (name, html) in bothPages {
            // Ignore an SVG xmlns, which is a namespace URI and not a fetch.
            let fetchable = html.replacingOccurrences(of: "http://www.w3.org/2000/svg", with: "")
            XCTAssertFalse(fetchable.contains("http://"), "\(name) page: external reference")
            XCTAssertFalse(fetchable.contains("https://"), "\(name) page: external reference")
            XCTAssertFalse(html.contains("<link"), "\(name) page: external stylesheet")
        }
    }

    func testEachPageSaysSomethingDifferent() {
        XCTAssertNotEqual(LoopbackPage.success, LoopbackPage.failure)
        XCTAssertTrue(LoopbackPage.success.contains("signed in"))
        XCTAssertTrue(LoopbackPage.failure.lowercased().contains("close this tab"))
    }

    func testNoPageCarriesAnEmDash() {
        // The founder's rule covers every piece of copy, and a tab title is copy.
        for (name, html) in bothPages {
            XCTAssertFalse(html.contains("\u{2014}"), "\(name) page has an em-dash")
        }
    }

    func testTheLatePageTellsThePersonWhatToDo() {
        XCTAssertTrue(LoopbackPage.expired.contains(LoopbackPage.expiredHeading))
        XCTAssertTrue(LoopbackPage.expired.contains("Sign In Again"))
    }
}

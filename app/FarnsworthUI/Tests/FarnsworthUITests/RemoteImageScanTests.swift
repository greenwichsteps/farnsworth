import XCTest
@testable import FarnsworthUI

/// GRE-188 §6.3: whether a message references remote images, which decides only whether the bar shows.
final class RemoteImageScanTests: XCTestCase {
    /// What "linear" has to beat, and it is deliberately loose.
    ///
    /// These tests separate two REGIMES, not two speeds. Measured on this codebase: the quadratic
    /// versions took 10,416 ms and 16,157 ms; the linear ones take 2 to 6 ms. Any bound anywhere in
    /// that gap catches the defect, so the only question is which end of the gap to sit at, and the
    /// answer is: as far from the linear side as possible.
    ///
    /// It was 500 ms, which is an arbitrary point in that gap, and a contended GitHub runner crossed
    /// it on the srcset bomb (CI, 2026-09-24) while the code was perfectly linear. A wall-clock
    /// assertion on shared hardware fails for reasons that have nothing to do with the thing it
    /// guards, and a test that cries wolf is worse than no test: the next red run gets re-run rather
    /// than read.
    ///
    /// Three seconds is still three to five times BELOW the quadratic measurements and five hundred
    /// times above the linear ones. Nothing is lost by the loosening except false alarms.
    private static let linearityBudget: Duration = .seconds(3)

    func testAnImgSrcOverHTTPOrHTTPSIsARemoteReference() {
        XCTAssertTrue(RemoteImageScan.references(html: "<img src=\"https://t.example/p.gif\">"))
        XCTAssertTrue(RemoteImageScan.references(html: "<img alt=\"x\" SRC='http://x.example/y.png'>"))
        XCTAssertTrue(RemoteImageScan.references(html: "<img width=1 src=https://x.example/y.png>"))
    }

    func testASrcsetCandidateIsARemoteReference() {
        XCTAssertTrue(RemoteImageScan.references(
            html: "<img src=\"cid:a\" srcset=\"cid:a 1x, https://x.example/b.png 2x\">"))
        XCTAssertTrue(RemoteImageScan.references(html: "<img srcset='https://x.example/b.png 2x'>"))
        XCTAssertTrue(RemoteImageScan.references(html: "<img srcset=https://x.example/b.png>"))
        XCTAssertFalse(RemoteImageScan.references(html: "<img srcset=\"cid:a 1x, cid:b 2x\">http"))
    }

    /// GRE-188 final review F4. This form really does load under `remoteAllowed`, so a tracker could pick
    /// it and never raise the bar on a message that is later trusted or opened under Always. Blocking was
    /// never affected by the miss; this is the bar's honesty.
    func testAnInputOfTypeImageIsARemoteReference() {
        XCTAssertTrue(RemoteImageScan.references(html: "<input type=image src=\"https://t.example/p.gif\">"))
        XCTAssertTrue(RemoteImageScan.references(html: "<input src='http://t.example/p.gif' TYPE=\"image\">"))
        XCTAssertFalse(RemoteImageScan.references(html: "<input type=\"text\" src=\"https://t.example/p.gif\">"),
                       "a text input loads nothing")
    }

    /// The other F4 form: an inline SVG `<image>`, in either of its two href spellings.
    func testAnSVGImageElementIsARemoteReference() {
        XCTAssertTrue(RemoteImageScan.references(html: "<svg><image href=\"https://t.example/p.png\"/></svg>"))
        XCTAssertTrue(RemoteImageScan.references(html: "<svg><image xlink:href='http://t.example/p.png'/></svg>"))
        XCTAssertFalse(RemoteImageScan.references(html: "<svg><image href=\"cid:a\"/></svg><p>http</p>"))
    }

    /// The two F4 patterns carry the same linearity obligation as the rest: a long unclosed run of the tag
    /// must not be quadratic. Fails if either drops `[^<>]` for something that scans past a tag boundary.
    func testTheInputAndSVGImagePatternsStayLinearOnAnUnclosedRun() {
        let html = String(repeating: "<input", count: 16_000) + String(repeating: "<image", count: 16_000) + "http"
        XCTAssertGreaterThan(html.utf8.count, 190_000)
        let clock = ContinuousClock()
        let start = clock.now
        let result = RemoteImageScan.references(html: html)
        let elapsed = clock.now - start
        XCTAssertFalse(result)
        XCTAssertLessThan(elapsed, Self.linearityBudget, "took \(elapsed)")
    }

    func testABackgroundAttributeIsARemoteReference() {
        XCTAssertTrue(RemoteImageScan.references(html: "<table><td background=\"https://x.example/bg.png\">"))
    }

    func testACSSURLIsARemoteReference() {
        XCTAssertTrue(RemoteImageScan.references(
            html: "<div style=\"background-image:url('https://x.example/bg.png')\">hi</div>"))
        XCTAssertTrue(RemoteImageScan.references(html: "<style>.h{background:url(http://x.example/y.png)}</style>"))
    }

    /// Fails if any `http` in the document counts: a link or a URL in the text loads nothing.
    func testEmbeddedImagesAndPlainLinksAreNotRemoteReferences() {
        XCTAssertFalse(RemoteImageScan.references(html: """
            <img src="cid:logo"><img src="data:image/png;base64,iVBORw==">
            <a href="https://example.com">site</a><p>See https://example.com</p>
            """))
    }

    /// A sender defeats the cheap `http` pre-check with four letters in a comment, then feeds the `srcset`
    /// pattern a long run with no whitespace, quote or `>` anywhere in it. Nothing renders and no click is
    /// needed: the scan runs for every message of a conversation on every load, on the main actor.
    /// Measured on the unbounded pattern: 12.8 KB = 146 ms, 25.6 KB = 639 ms, 51 KB = 2,586 ms,
    /// 102 KB = 10,416 ms.
    func testASrcsetBombDoesNotHangTheScan() {
        let unit = ".srcset="
        let html = "<!--http" + String(repeating: unit, count: (100 * 1024) / unit.utf8.count) + "-->"
        XCTAssertGreaterThan(html.utf8.count, 100_000)
        let clock = ContinuousClock()
        let start = clock.now
        let result = RemoteImageScan.references(html: html)
        let elapsed = clock.now - start
        XCTAssertFalse(result)
        XCTAssertLessThan(elapsed, Self.linearityBudget, "took \(elapsed)")
    }

    /// The second backtracking shape in this file, found by the re-review of the first fix wave.
    /// `\s*=\s*(?:["']|\s)*` is the same two-quantifiers-over-one-run adjacency that `["']?\s*` had, so a
    /// whitespace run after an `=` was still quadratic even after that fix. Measured at 20,000 spaces with
    /// the redundant `\s*` still in place: `<img src=` 9,176 ms, `<td background=` 15,999 ms,
    /// `<input type=image src=` 16,157 ms, `<image href=` 16,074 ms. Without it: 3, 2, 6 and 5 ms.
    func testAWhitespaceRunAfterAnAttributeEqualsDoesNotHangTheScan() {
        let spaces = String(repeating: " ", count: 20_000)
        for html in ["<img src=" + spaces + "x>http",
                     "<td background=" + spaces + "x>http",
                     "<input type=image src=" + spaces + "x>http",
                     "<image href=" + spaces + "x>http"] {
            let clock = ContinuousClock()
            let start = clock.now
            let result = RemoteImageScan.references(html: html)
            let elapsed = clock.now - start
            XCTAssertFalse(result, "\(html.prefix(24))")
            XCTAssertLessThan(elapsed, Self.linearityBudget, "took \(elapsed) for \(html.prefix(24))")
        }
    }

    /// GRE-188: the patterns must stay linear on hostile input. `references` runs per rendered message
    /// on the main actor (Task 6), so a slow pattern is a main-thread hang, not just wasted CPU.
    func testCompletesLinearlyOnAPathologicalCSSURL() {
        let html = "<div style=\"background:url(" + String(repeating: " ", count: 20_000) + "x)\">http"
        let clock = ContinuousClock()
        let start = clock.now
        let result = RemoteImageScan.references(html: html)
        let elapsed = clock.now - start
        XCTAssertFalse(result)
        XCTAssertLessThan(elapsed, Self.linearityBudget, "took \(elapsed)")
    }
}

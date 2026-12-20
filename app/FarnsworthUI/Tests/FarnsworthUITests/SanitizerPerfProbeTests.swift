import XCTest
@testable import FarnsworthUI

/// How long `EmailSanitizer.stripped` takes on malformed or hostile shapes as they double in size, and
/// on an ordinary newsletter-shaped body (the per-open constant). A linear sanitizer shows a ratio of
/// about 2 per doubling; the pre-rewrite one showed about 4 on several shapes. Opt-in, prints only.
///
///     FARNSWORTH_SANITIZER_PROBE=1 swift test -c release -Xswiftc -enable-testing \
///         --package-path app/FarnsworthUI --filter SanitizerPerfProbe
///
/// `FARNSWORTH_SANITIZER_PROBE=oracle` times the pre-rewrite copy in the test target instead.
final class SanitizerPerfProbeTests: XCTestCase {
    /// Each shape is one unit repeated to the target size.
    static let hostileShapes: [(String, String)] = [
        ("unclosed-a-attr", "<a x=1 "),                 // contenteditable lookahead, no `>` anywhere
        ("script-no-gt", "<script "),                   // opener with no `>`
        ("script-no-closer", "<script>x"),              // paired scan to the end, no `</script>`
        ("textarea-no-closer", "<textarea>x"),
        ("link-no-gt", "<link "),
        ("meta-no-gt", "<meta "),
        ("meta-far-gt", "<meta http "),
        ("ce-many-in-one-tag", " contenteditable"),     // one `<a` prefix, then this repeated
        ("on-handler-unquoted", " onx=\""),
        ("lt-only", "<"),
        ("form-no-closer", "<form>x"),
        ("handlers-in-nested-quotes", "<a t=\"<b t='/onx"),
    ]

    static func hostile(_ unit: String, bytes: Int) -> String {
        let prefix = unit == " contenteditable" ? "<a" : ""
        return prefix + String(repeating: unit, count: max(1, bytes / unit.utf8.count))
    }

    /// Table-heavy marketing mail, the common heavy case: nested tables, inline styles, links, images.
    static func newsletter(bytes: Int) -> String {
        let row = "<tr><td style=\"padding:12px 24px;font-family:Helvetica,Arial,sans-serif;color:#333\">"
            + "<a href=\"https://example.com/track?id=12345&amp;u=abc\" style=\"color:#0066cc\">"
            + "<img src=\"https://cdn.example.com/img/hero.png\" width=\"600\" alt=\"Sale\" border=\"0\"></a>"
            + "<p style=\"margin:0 0 8px\">This week only: 20% off everything in the store. Select items, "
            + "terms apply. Use code SAVE20 at checkout.</p></td></tr>\n"
        var s = "<html><head><style>.x{color:red}</style></head><body><table width=\"100%\" cellpadding=\"0\">"
        while s.utf8.count < bytes { s += row }
        return s + "</table></body></html>"
    }

    private func ms(_ body: () -> Void) -> Double {
        let start = ContinuousClock.now
        body()
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    func testProbe() throws {
        guard let mode = ProcessInfo.processInfo.environment["FARNSWORTH_SANITIZER_PROBE"] else {
            throw XCTSkip("set FARNSWORTH_SANITIZER_PROBE=1 (or =oracle)")
        }
        let oracle = mode == "oracle"
        let strip: (String) -> String = { oracle ? EmailSanitizerOracle.stripped($0) : EmailSanitizer.stripped($0) }
        for (name, unit) in Self.hostileShapes {
            var prev: Double?
            var line = "SANITIZER-PROBE \(mode) \(name):"
            for kb in [8, 16, 32, 64] {
                let input = Self.hostile(unit, bytes: kb * 1024)
                let t = ms { _ = strip(input) }
                line += String(format: " %dKB=%.1fms", kb, t)
                if let p = prev, p > 0.05 { line += String(format: "(x%.1f)", t / p) }
                prev = t
            }
            print(line)
        }
        for mb in [1, 2] {
            let input = Self.newsletter(bytes: mb * 1024 * 1024)
            _ = strip(Self.newsletter(bytes: 4096))   // warm the regex caches
            let t = ms { _ = strip(input) }
            print(String(format: "SANITIZER-PROBE %@ newsletter-%dMB=%.1fms", mode, mb, t))
        }
    }
}

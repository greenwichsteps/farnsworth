import Foundation

/// Whether an email references remote images (GRE-188 §6.3): `http://` or `https://` in an `<img src>`,
/// a `srcset`, a `background=` attribute, a CSS `url(...)`, an `<input type=image src>` or an SVG
/// `<image href>`.
///
/// It only decides whether the "Remote images are hidden" bar shows. Blocking is the CSP's and the
/// content rule list's job, so a miss means no bar with the images still blocked, and a false positive
/// means a bar whose button changes nothing visible.
///
/// Known misses, all no-behaviour-change (GRE-188): an entity-quoted CSS `url(&quot;https://...&quot;)`;
/// an `alt` attribute containing `>`; a `srcset` whose first `http` sits more than 256 characters into the
/// value (see `patterns`).
/// A protocol-relative reference (`//host/x.png`) is deliberately ignored: `EmailWebView` loads with a
/// nil base URL, so a scheme-relative URL can never resolve and nothing would actually load.
enum RemoteImageScan {
    /// Every quantifier here is written to stay LINEAR in the input length, and that has taken two rounds.
    /// `["']?\s*` after an `=` looks harmless but is not: it lets an optional match and a repeated match
    /// both consume the same run of whitespace, so a long run with no `https?://` at the end backtracks
    /// quadratically (measured: 33s on 40,000 spaces). `(?:["']|\s)*` is one alternation rather than two
    /// adjacent quantifiers, which fixed that half and left the other, unnoticed until the GRE-188
    /// re-review: `\s*=\s*` in FRONT of that alternation is the same adjacency, two quantifiers over one
    /// run of whitespace. Measured on 20,000 spaces, `<td background=` took 15,999 ms, `<image href=`
    /// 16,074 ms, `<input type=image src=` 16,157 ms and `<img src=` 9,176 ms.
    ///
    /// The `\s*` AFTER the `=` is redundant, since the alternation absorbs whitespace on its own, so it is
    /// gone from every pattern that had one: those runs are now 2 to 6 ms, and all the real spellings
    /// answer the same (`src = `, `src=` then a newline and a quoted value, `src="  https://..."`).
    /// `srcset` keeps its `\s*` on purpose, because its alternatives cannot begin with whitespace, so there
    /// is no adjacency to remove and removing it would stop `srcset = "https://..."` matching. `url(` has
    /// no `=` and never had one.
    ///
    /// Likewise `<img\b[^>]*?` scans past every other `<img` in a long unclosed run (2.5s on 32 KB of
    /// `<img` with no `>`); `[^<>]*?` stops at the next tag boundary instead.
    ///
    /// `srcset`'s three alternatives are bounded to 256 characters each, which is the one bound here that
    /// costs an answer rather than only time. Unbounded they backtrack quadratically on a run with no
    /// whitespace, quote or `>` in it: measured, a 102 KB body of repeated `.srcset=` took 10,416 ms, and
    /// 0.153 s bounded. Real `srcset` values answer the same, since a candidate list names its first URL
    /// straight away; a value whose first `http` sits more than 256 characters in is a new known miss.
    private static let patterns: [NSRegularExpression] = [
        #"<img\b[^<>]*?(?<![\w-])src\s*=(?:["']|\s)*https?://"#,
        #"(?<![\w-])srcset\s*=\s*(?:"[^"]{0,256}|'[^']{0,256}|[^\s>]{0,256})https?://"#,
        #"(?<![\w-])background\s*=(?:["']|\s)*https?://"#,
        #"url\((?:["']|\s)*https?://"#,
        // An `<input type=image>` submits through an image it loads like any other. The two attributes
        // come in either order, so `type` is checked by a lookahead over the same tag and only `src` is
        // consumed. Both scans stop at the next tag boundary, so the cost stays linear in the tag.
        // `image\b` also accepts `type="image/x"`, which is not a real image input: that is a false
        // positive, meaning a bar whose Load images changes nothing visible, which is the cheap direction.
        #"<input\b(?=[^<>]*?(?<![\w-])type\s*=(?:["']|\s)*image\b)[^<>]*?(?<![\w-])src\s*=(?:["']|\s)*https?://"#,
        // An SVG `<image>` inside the body, in both href spellings. `<image\b` cannot match `<img`, whose
        // own pattern is the first one here.
        #"<image\b[^<>]*?(?<![\w-])(?:xlink:)?href\s*=(?:["']|\s)*https?://"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func references(html: String) -> Bool {
        guard html.range(of: "http", options: .caseInsensitive) != nil else { return false }
        let range = NSRange(location: 0, length: (html as NSString).length)
        return patterns.contains { $0.firstMatch(in: html, range: range) != nil }
    }
}

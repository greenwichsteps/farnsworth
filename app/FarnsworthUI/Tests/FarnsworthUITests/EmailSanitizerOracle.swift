import Foundation

/// The sanitizer's stripping AS IT WAS before the linear-time rewrite (commit 9425978), kept verbatim in
/// the TEST target only, as the oracle `EmailSanitizerDifferentialTests` compares the shipped version
/// against. It is correct and super-linear (quadratic or worse on unclosed tags, see
/// `SanitizerPerfProbeTests`), which is why it is not the shipped one. Do not "fix" it: its output
/// is the definition the rewrite must reproduce.
enum EmailSanitizerOracle {
    static func stripped(_ raw: String) -> String {
        var h = raw
        // The one change since 9425978: `frameset` and `frame` (security review H1), as the shipped list.
        // And since 2026-12-19: a form loses its tags and keeps its content, and event handlers are not cut
        // (the shipped version breaks their names with a joiner, which the comparison takes out).
        for tag in ["script", "iframe", "frameset", "frame", "object", "embed", "form", "applet", "textarea", "select"] {
            if tag == "form", h.range(of: "(?i)<form\\b", options: .regularExpression) != nil { h = sub("(?i)<form\\b[^>]*>", h, ""); h = sub("(?i)</form\\s*>", h, "") }
            if tag == "form" { continue }
            h = sub("(?is)<\(tag)\\b[^>]*>.*?</\(tag)\\s*>", h, "")   // paired
            h = sub("(?is)<\(tag)\\b[^>]*>", h, "")                    // unmatched opener
        }
        h = sub("(?is)<input\\b[^>]*>", h, "")                                    // void: no closer
        var previous: String
        repeat {
            previous = h
            h = sub("(?i)(<[a-z][^>]*?)\\scontenteditable(?:\\s*=\\s*(?:\"[^\"]*\"|'[^']*'|[^\\s>]+))?", h, "$1")
        } while h != previous
        h = sub("(?i)(?:-webkit-)?user-modify(\\s*:)", h, "x-removed$1")
        h = sub("(?is)<(?:link|base)\\b[^>]*>", h, "")                            // remote CSS, base href
        h = sub("(?is)<meta\\b[^>]*http-equiv\\s*=\\s*[\"']?refresh[^>]*>", h, "") // redirect
        h = sub("(?i)javascript:", h, "unsafe:")                                  // inert JS URLs
        return h
    }

    private static func sub(_ pattern: String, _ s: String, _ repl: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: repl)
    }
}

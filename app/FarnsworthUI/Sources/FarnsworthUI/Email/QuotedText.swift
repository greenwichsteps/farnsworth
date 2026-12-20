import Foundation

/// Splits an email body into the newly-written portion and the quoted reply history.
/// Pure and headless-testable; regex/string based (matches EmailSanitizer's approach).
/// Safe fallback everywhere: if no quote boundary is found, the whole body is `visible`
/// and `quoted`/`trimmed` is nil, so the UI shows no toggle.
enum QuotedText {
    static func splitPlain(_ text: String) -> (visible: String, quoted: String?) {
        guard let cut = firstPlainQuoteIndex(in: text) else {
            return (text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        }
        let visible = String(text[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = String(text[cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return quoted.isEmpty ? (visible, nil) : (visible, quoted)
    }

    /// The attribution line a mail client writes above quoted history, in the languages Gmail ships
    /// it in (GRE-275).
    ///
    /// **Localised because the language follows the SENDER, not the reader.** An English-speaking user
    /// with a German colleague receives replies headed "Am ... schrieb ...:", and with only the
    /// English pattern none of them ever collapsed: the whole quoted thread rendered as body text,
    /// growing with every round. This is not a localisation nicety, it is the common case for anyone
    /// who corresponds across languages.
    ///
    /// Each pattern is anchored at a line start AND requires the verb, so a false positive needs both
    /// the opening word and the verb within 400 characters of it. "El" and "Il" are ordinary words;
    /// "escribió:" and "ha scritto:" are not.
    private static let attributionPatterns = [
        #"(?m)^On\b[\s\S]{0,400}?\bwrote:"#,                  // English
        #"(?m)^Am\b[\s\S]{0,400}?\bschrieb\b[^:\n]{0,80}:"#,  // German
        #"(?m)^Le\b[\s\S]{0,400}?\ba écrit\s*:"#,             // French (space before colon)
        #"(?m)^El\b[\s\S]{0,400}?\bescribió:"#,               // Spanish
        #"(?m)^Em\b[\s\S]{0,400}?\bescreveu:"#,               // Portuguese
        #"(?m)^Il\b[\s\S]{0,400}?\bha scritto:"#,             // Italian
        #"(?m)^Op\b[\s\S]{0,400}?\bschreef\b[^:\n]{0,80}:"#,  // Dutch
    ]

    /// Earliest start index of the quoted history, or nil.
    private static func firstPlainQuoteIndex(in text: String) -> String.Index? {
        var best: String.Index?
        func consider(_ idx: String.Index?) {
            guard let idx else { return }
            if best == nil || idx < best! { best = idx }
        }
        // 1) The attribution line, which may wrap (bounded, dot-matches-newline).
        for pattern in attributionPatterns { consider(regexStart(in: text, pattern: pattern)) }
        // 2) A RUN of caret-quoted lines, never a single one (GRE-275).
        //
        // `^\s*>` alone cut at the first ">" anywhere, which is the over-trim this issue names: a
        // markdown blockquote, a shell prompt or a pasted diff in the user's OWN writing hid
        // everything after it behind the "•••". Two consecutive quoted lines is the cheapest thing
        // that is almost never accidental.
        //
        // The cost is that a genuine ONE-line quote no longer collapses, and that is the right way to
        // be wrong: showing a line of quoted text is a smaller failure than hiding a page of written
        // text.
        consider(regexStart(in: text, pattern: #"(?m)^[ \t]*>[^\n]*\n[ \t]*>"#))
        // 3) Original-message / forwarded dividers.
        consider(rangeStart(in: text, of: "-----Original Message-----"))
        consider(rangeStart(in: text, of: "-------- Forwarded message"))
        // 4) Outlook's header block, which it writes INSTEAD of a divider in most modern versions.
        //    `From:` alone is far too common in ordinary prose, so `Sent:` or `Date:` must follow it
        //    within a few lines, which is the shape only a quoted header has.
        consider(regexStart(in: text,
                            pattern: #"(?m)^From:[^\n]*\n(?:[^\n]*\n){0,3}?[ \t]*(?:Sent|Date):"#))
        return best
    }

    private static func rangeStart(in text: String, of needle: String) -> String.Index? {
        text.range(of: needle)?.lowerBound
    }

    private static func regexStart(in text: String, pattern: String) -> String.Index? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              let r = Range(m.range, in: text) else { return nil }
        return r.lowerBound
    }

    // The HTML side moved to the email view's DOM (GRE-275, `EmailQuoteFold`): it finds the quote by
    // structure, not by searching the HTML text, and folds it in place.
}

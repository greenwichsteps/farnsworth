import Foundation

/// Whether text the user typed talks about an attachment (GRE-575). English only (v1).
///
/// Judged one clause at a time (split at sentence marks, commas, semicolons and colons). Wording that means "I am attaching something" fires; a clause that
/// negates it, or that talks about the RECIPIENT's attachment, does not, because a false alarm costs
/// the user a click on every such send and a miss costs nothing the app did not already cost.
enum AttachmentMention {
    static func mentions(in text: String) -> Bool {
        let normalized = text.replacingOccurrences(of: "\u{2019}", with: "'").lowercased()
        // Clauses, not just sentences: "No worries, I've attached it" must not be silenced by the
        // negation in its first half, while "there is no attachment" stays one clause.
        let clauses = normalized.split(whereSeparator: { ".!?\n\r,;:".contains($0) })
        return clauses.contains { fires(String($0)) }
    }

    private static func fires(_ s: String) -> Bool {
        guard matches(trigger, s) else { return false }
        return !matches(suppressor, s)
    }

    private static func matches(_ regex: NSRegularExpression, _ s: String) -> Bool {
        regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    private static func make(_ pattern: String) -> NSRegularExpression {
        // A literal pattern, checked by the tests; a typo is a programmer error.
        try! NSRegularExpression(pattern: pattern)
    }

    private static let trigger = make(
        #"\b(attach(ed|ing|ment|ments)?|enclos(ed|ing|ure|ures)|see the (file|files|pdf|document|spreadsheet)|here(?: is|'s| are) the (file|files|pdf|document|spreadsheet))\b"#)

    private static let suppressor = make([
        #"\b(no|not|without|never|cannot)\b"#, #"n't\b"#,
        #"\byour attach"#, #"\byou(?:'ve| have)? attached\b"#,
        #"\bthank(?:s| you)?\b.*\battach"#,
        #"\b(please|pls|could you|can you|would you|will you|if you)\b.*\battach\b"#,
        #"\battachment (style|styles|theory|issues?|disorder)\b"#, #"\bemotional attachment\b"#,
        #"\battached to (?!this (email|message)|the (email|message))"#,
    ].joined(separator: "|"))
}

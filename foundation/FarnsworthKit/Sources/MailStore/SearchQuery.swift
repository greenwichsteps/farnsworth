import Foundation

/// Gmail's search syntax, parsed (GRE-202).
///
/// Until now `searchLocal` tokenised the WHOLE query into FTS terms, so `from:lee invoice` looked for
/// messages containing the word "from". The server half has always understood operators, because
/// Gmail parses them itself — so a search typed with operators found the right mail only after the
/// round trip, and the local half quietly answered a different question in the meantime.
///
/// This is deliberately a SUBSET, and the boundary is what the local store can actually answer.
/// Anything not listed here stays in the free text and still reaches Gmail verbatim, which is the
/// safe direction: an unrecognised operator makes the local half broader, never wrong.
///
/// Not supported locally, and each is a real difference rather than an oversight: `OR` and
/// parenthesised groups (every term here is ANDed), date operators (`before:`, `older_than:`),
/// `filename:`, `size:`, and `cc:`/`bcc:` (the store keeps them, but Gmail's own `to:` covers them
/// and splitting the difference would be a third answer to one question).
public struct SearchQuery: Equatable, Sendable {
    /// What the FTS index is asked for: the words with no operator attached.
    public var text: [String] = []
    /// Words that must NOT appear, from `-word`.
    public var excluded: [String] = []
    /// A phrase in quotes, matched as a unit rather than as separate words.
    public var phrases: [String] = []

    public var from: [String] = []
    public var to: [String] = []
    public var subject: [String] = []
    /// `label:` and `in:`, which Gmail treats as the same question for a user label.
    public var labels: [String] = []

    public var hasAttachment = false
    public var isUnread = false
    public var isRead = false
    public var isStarred = false
    public var isImportant = false

    public init() {}

    /// True when nothing but operators was typed, so the FTS half has nothing to match and the
    /// operators alone decide the result.
    public var hasFreeText: Bool { !text.isEmpty || !phrases.isEmpty }

    /// True when the query says nothing at all.
    public var isEmpty: Bool {
        !hasFreeText && excluded.isEmpty && from.isEmpty && to.isEmpty && subject.isEmpty
            && labels.isEmpty && !hasAttachment && !isUnread && !isRead && !isStarred && !isImportant
    }

    /// Parses Gmail's syntax out of a raw query string.
    ///
    /// Quoting is honoured everywhere it can be: `subject:"quarterly report"` is one subject term,
    /// and a bare `"quarterly report"` is one phrase. Gmail accepts both and users type both.
    public static func parse(_ raw: String) -> SearchQuery {
        var q = SearchQuery()
        for token in tokenise(raw) {
            guard let colon = token.value.firstIndex(of: ":"), !token.wasQuoted else {
                add(free: token, to: &q)
                continue
            }
            let name = token.value[token.value.startIndex..<colon].lowercased()
            let value = String(token.value[token.value.index(after: colon)...])
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard !value.isEmpty else { add(free: token, to: &q); continue }
            switch name {
            case "from": q.from.append(value)
            case "to": q.to.append(value)
            case "subject": q.subject.append(value)
            case "label", "in": q.labels.append(value)
            case "has" where value.lowercased() == "attachment": q.hasAttachment = true
            case "is":
                switch value.lowercased() {
                case "unread": q.isUnread = true
                case "read": q.isRead = true
                case "starred": q.isStarred = true
                case "important": q.isImportant = true
                // An `is:` we do not know stays free text, so it still reaches Gmail and the local
                // half merely fails to narrow. Broader, never wrong.
                default: add(free: token, to: &q)
                }
            // Same for an operator we have never heard of: `filename:report.pdf` is left whole, and
            // Gmail answers it on the round trip.
            default: add(free: token, to: &q)
            }
        }
        return q
    }

    private static func add(free token: Token, to q: inout SearchQuery) {
        if token.wasQuoted {
            q.phrases.append(token.value)
        } else if token.value.hasPrefix("-"), token.value.count > 1 {
            q.excluded.append(String(token.value.dropFirst()))
        } else {
            q.text.append(token.value)
        }
    }

    struct Token: Equatable {
        let value: String
        /// Whether the WHOLE token was quoted, which is what distinguishes a phrase from a word and
        /// stops `"a:b"` being read as an operator.
        let wasQuoted: Bool
    }

    /// Splits on whitespace, keeping quoted runs together.
    ///
    /// The quote may open mid-token (`subject:"two words"`), which is why this tracks quoting per
    /// character rather than testing whether a token starts with one.
    static func tokenise(_ raw: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var inQuotes = false
        var sawQuote = false
        var startedWithQuote = false

        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                tokens.append(Token(value: trimmed, wasQuoted: startedWithQuote && sawQuote))
            }
            current = ""
            sawQuote = false
            startedWithQuote = false
        }

        for ch in raw {
            if ch == "\"" {
                if current.isEmpty && !sawQuote { startedWithQuote = true }
                sawQuote = true
                inQuotes.toggle()
                continue
            }
            if ch.isWhitespace && !inQuotes {
                flush()
            } else {
                current.append(ch)
            }
        }
        flush()
        return tokens
    }
}

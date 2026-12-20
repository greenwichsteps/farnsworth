import Foundation

/// The two alternatives of one outgoing message.
///
/// Every send builds BOTH (`MIMEBuilder` emits `multipart/alternative` when it has the pair), so
/// anything spliced into one has to be spliced into the other or the two parts start telling different
/// stories to different recipients.
public struct OutgoingBody: Equatable, Sendable {
    public let html: String
    public let text: String

    public init(html: String, text: String) {
        self.html = html
        self.text = text
    }
}

/// Assembles what the user typed, their signature and the quoted original into one message (GRE-199).
///
/// **Why the signature and the quote are not simply typed into the editor.** The composer is an
/// `NSTextView` and `RichTextHTML` serialises it down to a deliberately narrow allowlist —
/// `<div>/<b>/<i>/<u>/<a>` plus lists — which is what lets this project say exactly what it emits
/// (GRE-197). A real Gmail signature does not survive that: the founder's own is a `<table>` of
/// `<font>` tags around a remote `<img>`, so passing it through the editor would drop the layout, the
/// colours and the logo, silently, on every send. The user would never see it happen; the recipient
/// would.
///
/// So these regions are carried VERBATIM and joined here instead. The editor owns what the user typed
/// and nothing else.
///
/// Order is the founder's (2026-09-23): typed, then signature, then quote. A signature below the
/// quoted original reads as though it belongs to the person being quoted.
public enum ComposeAssembly {
    /// One blank line between regions in the plain alternative, and a `<div><br></div>` in the HTML —
    /// the spacer Gmail itself emits, rather than a margin, because a margin does not survive being
    /// quoted by the next client down the chain.
    static let htmlSpacer = "<div><br></div>"

    public static func assemble(typed: OutgoingBody,
                                signatureHTML: String?,
                                quoted: OutgoingBody?) -> OutgoingBody {
        var html = typed.html
        var text = typed.text
        /// The user's own trailing blank line already IS the gap. Adding a spacer on top of it stacks
        /// blank lines, and a reply opens with exactly that blank line under the caret (GRE-482).
        ///
        /// The plain side follows the same rule (GRE-512 final review, M9): one blank line between
        /// regions, counting what the text already ends with. It used to join with a blank line
        /// regardless, so a reply's plain part had one more blank line than its HTML, and a reopened
        /// draft (its editor is the plain part) grew one on every round trip.
        func append(_ chunk: String, plain: String) {
            if !html.hasSuffix(htmlSpacer) && !html.isEmpty { html += htmlSpacer }
            html += chunk
            if !text.isEmpty, !text.hasSuffix("\n\n") {
                text += text.hasSuffix("\n") ? "\n" : "\n\n"
            }
            text += plain
        }
        if let signatureHTML, !signatureHTML.trimmed.isEmpty {
            append(signatureHTML, plain: signatureText(signatureHTML))
        }
        if let quoted, !(quoted.html.trimmed.isEmpty && quoted.text.trimmed.isEmpty) {
            append(quoted.html, plain: quoted.text)
        }
        return OutgoingBody(html: html, text: text)
    }

    /// The signature as `assemble` writes it into the plain alternative. The one rendering of it:
    /// `endsWithSignature` matches against this, so what it looks for is exactly the bytes this app
    /// puts in a message.
    static func signatureText(_ signatureHTML: String) -> String {
        PlainText.from(html: signatureHTML)
    }

    /// Where the signature `assemble` would add for `signatureHTML` sits in `typed`, the part of a
    /// reopened draft ABOVE its quoted original (the whole plain text when there is none) (GRE-512
    /// Task 6).
    enum SignatureMatch: Equatable {
        /// `typed` ENDS with it: its last words are the signature's, and the first of them STARTS a
        /// line. `cut` (UTF-16) is the signature plus the blank-line run before it, back to the end
        /// of the previous word: exactly what `assemble` put there, nothing typed.
        case atEnd(cut: NSRange)
        /// The signature's words fill whole lines, but text follows them (a line typed below a
        /// signature). Not cut, since where the user's text begins is theirs; seen, so not added again.
        /// `range` (UTF-16) is where its words sit, so a scan can leave them out (GRE-575).
        case inside(range: NSRange)
    }

    /// The case this exists for: Undo Send leaves the draft holding the ASSEMBLED message, and
    /// `assemble` always writes the signature LAST before the quote, on a line of its own. It never
    /// looks into the quote. A short signature ("Lee") in a quoted greeting, an attribution line, the
    /// middle of a line or the end of a sentence ("...ask Lee") is not a signature. Words are
    /// compared, so any run of whitespace matches any other, because a line ending can change on the
    /// way through MIME and Gmail. A signature with no text (empty, or an image alone) never matches.
    static func signatureMatch(in typed: String, signatureHTML: String) -> SignatureMatch? {
        let signature = signatureText(signatureHTML).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !signature.isEmpty else { return nil }
        struct Word { var text = ""; var start = 0; var end = 0; var startsLine = true; var endsLine = true }
        var words: [Word] = []
        var offset = 0
        var inWord = false
        var lineBreakSince = true
        for ch in typed {
            let width = ch.utf16.count
            if ch.isWhitespace {
                inWord = false
                if ch.isNewline { lineBreakSince = true; if !words.isEmpty { words[words.count - 1].endsLine = true } }
            } else {
                if !inWord {
                    if !words.isEmpty, !lineBreakSince { words[words.count - 1].endsLine = false }
                    words.append(Word(start: offset, startsLine: lineBreakSince))
                    inWord = true
                    lineBreakSince = false
                }
                words[words.count - 1].text.append(ch)
                words[words.count - 1].end = offset + width
            }
            offset += width
        }
        let k = signature.count
        guard words.count >= k else { return nil }
        let tail = words.suffix(k)
        if tail.first!.startsLine, tail.map(\.text) == signature {
            let from = words.count > k ? words[words.count - k - 1].end : 0
            return .atEnd(cut: NSRange(location: from, length: tail.last!.end - from))
        }
        for i in 0...(words.count - k) where words[i].startsLine && words[i + k - 1].endsLine {
            if words[i..<(i + k)].map(\.text) == signature {
                return .inside(range: NSRange(location: words[i].start, length: words[i + k - 1].end - words[i].start))
            }
        }
        return nil
    }

    /// Whether `typed` ends with the signature on a line of its own: `signatureMatch` is `.atEnd`.
    static func endsWithSignature(_ typed: String, signatureHTML: String) -> Bool {
        if case .atEnd = signatureMatch(in: typed, signatureHTML: signatureHTML) { return true }
        return false
    }

    /// Whether a draft's stored HTML already carries a signature above its quote (fix 1, M3): Gmail's
    /// own signature block (`class="gmail_signature"`), or this identity's signature verbatim, which
    /// is how `assemble` inserts it. Only the part before the quoted original counts (Gmail's
    /// `gmail_quote`, or a `<blockquote>`): a quoted Gmail message carries its sender's signature block.
    ///
    /// The verbatim match is ANCHORED (final review, M2), like the plain-text one: the signature must
    /// be the last thing in that part, once trailing spacers, line breaks, closing `</div>`s and
    /// whitespace are trimmed from both. A signature with no markup ("Lee Wang") otherwise matched the
    /// attribution line of this app's own quote, which carries no quote marker.
    static func htmlHoldsSignature(_ html: String, signatureHTML: String) -> Bool {
        let quoteMarkers = ["gmail_quote", "<blockquote"]
        let cut = quoteMarkers.compactMap { marker -> String.Index? in
            guard let r = html.range(of: marker, options: .caseInsensitive) else { return nil }
            // The tag's own `<` (app/compose-quote-design.md §4), so the part above does not end in a
            // half tag (`<div class="`) once this app's own quote is a `gmail_quote`.
            return marker.hasPrefix("<") ? r.lowerBound : (html[..<r.lowerBound].lastIndex(of: "<") ?? r.lowerBound)
        }.min()
        let above = cut.map { String(html[..<$0]) } ?? html
        if above.contains("class=\"gmail_signature\"") { return true }
        let signature = trimmedTail(signatureHTML)
        return !signature.isEmpty && trimmedTail(above).hasSuffix(signature)
    }

    /// `html` without what may trail a signature and is not part of it: whitespace, `htmlSpacer`,
    /// `<br>` in its spellings, and closing `</div>`s (Gmail wraps a body in `<div dir="ltr">`).
    private static func trimmedTail(_ html: String) -> String {
        var s = html.trimmed
        let trailers = [htmlSpacer, "<br>", "<br/>", "<br />", "</div>"]
        while let t = trailers.first(where: { s.lowercased().hasSuffix($0) }) {
            s = String(s.dropLast(t.count)).trimmed
        }
        return s
    }
}

/// A readable plain-text rendering of HTML, for the `text/plain` half of a message we are sending.
///
/// Not a parser and not trying to be. Its one job is that a recipient whose client shows the plain
/// alternative sees the signature's WORDS rather than its markup. Scope is deliberately the HTML we
/// put there ourselves — a Gmail signature — not hostile sender HTML, which is `EmailSanitizer`'s
/// problem and is never fed through here.
enum PlainText {
    /// Tags that end a line. `<br>` and the block elements a signature actually uses; everything else
    /// is dropped without a break, so `<b>Lee</b> Wang` stays one word pair rather than three lines.
    private static let breaking = ["br", "p", "div", "tr", "li", "h1", "h2", "h3", "table"]

    static func from(html: String) -> String {
        var out = ""
        var tag = ""
        var inTag = false
        for ch in html {
            switch ch {
            case "<":
                inTag = true
                tag = ""
            case ">" where inTag:
                inTag = false
                // `</div`, `<br/`, `<td colspan=2` -> `div`, `br`, `td`
                let name = tag.drop(while: { $0 == "/" })
                    .prefix(while: { $0.isLetter || $0.isNumber })
                    .lowercased()
                if breaking.contains(name), !out.hasSuffix("\n") { out.append("\n") }
            case _ where inTag:
                tag.append(ch)
            default:
                out.append(ch)
            }
        }
        // Entities last: decoding first would let a `&lt;div&gt;` in the signature's own text be read
        // as a tag by the loop above.
        return HTMLEntities.decode(out)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .replacingOccurrences(of: "\n\n\n", with: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension PlainText {
    /// Tags whose CONTENT is never text a reader saw.
    private static let invisible: Set<String> = ["head", "style", "script", "title", "template"]
    private static let quoteBreaking: Set<String> = ["br", "p", "div", "tr", "li", "h1", "h2", "h3", "h4", "h5",
                                                     "h6", "table", "blockquote", "ul", "ol", "hr", "pre"]

    /// The text a received message's HTML DISPLAYS, for quoting it (security review M1, 2026-10-02):
    /// `<style>`, `<script>` and `<head>` contents dropped (a newsletter's CSS used to reach the quote),
    /// source whitespace collapsed as a browser does, and each `<blockquote>` level kept as a "> "
    /// prefix so quoted history keeps its depth. `from(html:)` stays as it is for signatures.
    ///
    /// `keepingBlankLines`, for the user's own draft reopened (`RichTextImport`): a `<br>` that starts a
    /// line is an empty line, as a browser draws it, so Gmail's `<div><br></div>` (and this app's) reads
    /// back as the blank line it was typed as, and runs of them are kept. A quote collapses them.
    static func quotable(html: String, keepingBlankLines: Bool = false) -> String {
        // Comments first (security review, 2026-11-03): one holding a ">" otherwise leaked its words
        // into the quote, and `RichTextImport` must see exactly the same visible markup as this.
        let html = withoutComments(html)
        var out = ""
        var tag = ""
        var inTag = false
        var skipping: String?        // the invisible element being skipped, until its closing tag
        var depth = 0
        var atLineStart = true
        func breakLine() {
            if !out.isEmpty, !out.hasSuffix("\n") { out.append("\n") }
            atLineStart = true
        }
        for ch in html {
            switch ch {
            case "<":
                inTag = true
                tag = ""
            case ">" where inTag:
                inTag = false
                let closing = tag.hasPrefix("/")
                let name = tag.drop(while: { $0 == "/" }).prefix(while: { $0.isLetter || $0.isNumber }).lowercased()
                if let skip = skipping {
                    if closing, name == skip { skipping = nil }
                    continue
                }
                if !closing, invisible.contains(name), !tag.hasSuffix("/") { skipping = name; continue }
                if name == "blockquote" { depth = max(0, depth + (closing ? -1 : 1)) }
                if keepingBlankLines, name == "br", !closing {
                    if atLineStart { out.append(String(repeating: "> ", count: depth)) }
                    out.append("\n")
                    atLineStart = true
                    continue
                }
                if quoteBreaking.contains(name) { breakLine() }
            case _ where inTag:
                tag.append(ch)
            case _ where skipping != nil:
                continue
            default:
                let c: Character = (ch == "\n" || ch == "\r" || ch == "\t" || ch == "\r\n") ? " " : ch
                if c == " " {
                    if atLineStart || out.hasSuffix(" ") { continue }
                    out.append(" ")
                } else {
                    if atLineStart { out.append(String(repeating: "> ", count: depth)); atLineStart = false }
                    out.append(c)
                }
            }
        }
        return HTMLEntities.decode(out)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .replacingOccurrences(of: "\n\n\n", with: keepingBlankLines ? "\n\n\n" : "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `html` without its comments, ended as HTML's tokenizer ends them: at `-->` or `--!>`, at once
    /// for `<!-->` and `<!--->`, and at the end of the input when unterminated. Where this still
    /// differs from a browser (a `<!--` inside an attribute or a `<style>`), it removes MORE, never
    /// less, so nothing hidden can survive it: at worst a visible line is not quoted.
    static func withoutComments(_ html: String) -> String {
        html.replacingOccurrences(of: #"<!--(?:-?>|[\s\S]*?(?:--!?>|$))"#, with: "", options: .regularExpression)
    }

    /// Whether a message's plain part says what its HTML displayed: the same letters and digits, once
    /// the " <https://…>" Gmail writes after link text is set aside. Spacing, line breaks and ">"
    /// markers do not count.
    static func saysTheSame(_ plain: String, as shown: String) -> Bool {
        func letters(_ s: String) -> String {
            let withoutLinks = s.replacingOccurrences(of: #"<(?:https?|mailto):[^>\s]*>"#, with: "",
                                                      options: .regularExpression)
            return String(withoutLinks.lowercased().unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
        }
        return letters(plain) == letters(shown)
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

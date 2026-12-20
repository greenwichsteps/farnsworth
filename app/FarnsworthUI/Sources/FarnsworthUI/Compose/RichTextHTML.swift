import AppKit

extension NSAttributedString.Key {
    /// Marks a list paragraph and its kind ("ul" | "ol"); spans the whole paragraph.
    static let fwListKind = NSAttributedString.Key("fw.listKind")
    /// Tags the leading marker run ("•\t" / "1.\t") so it is stripped on serialize + treated as a unit in the editor.
    static let fwListMarker = NSAttributedString.Key("fw.listMarker")
    /// Marks the quoted original in a reply or forward (GRE-199).
    ///
    /// An ATTRIBUTE rather than a remembered offset, because the user types above the quote and every
    /// keystroke would move a stored index. The attribute travels with the text for free, which is the
    /// same reason `fwListKind` is one.
    static let fwQuote = NSAttributedString.Key("fw.quote")
}

/// NSAttributedString -> a whitelist of email-safe semantic HTML. NOT Cocoa's `.html` export
/// (bloated/non-portable). Only ever emits <div>/<b>/<i>/<u>/<a>/<ul>/<ol>/<li>, plus, for the quoted
/// original, Gmail's quote: <div class="gmail_quote">, <div class="gmail_attr"> and <blockquote> with a
/// fixed style (app/compose-quote-design.md). Every attribute value is a constant, so the output is
/// inherently safe.
enum RichTextHTML {
    /// The first character of the quoted original (`.fwQuote`), or nil when there is none.
    static func quoteStart(in attributed: NSAttributedString) -> Int? {
        var start: Int?
        attributed.enumerateAttribute(.fwQuote, in: NSRange(location: 0, length: attributed.length)) { value, range, stop in
            if value != nil { start = range.location; stop.pointee = true }
        }
        return start
    }

    /// A quoted line's level and the length of all its markers: "> > a" and ">> a" are level 2
    /// (founder, 2026-11-03: a deeper level used to go out as literal "> " text inside ONE bar, where
    /// Gmail nests a bar per level).
    static func quoteDepth(_ line: String) -> (depth: Int, length: Int) {
        var depth = 0, length = 0
        var rest = Substring(line)
        while rest.hasPrefix(">") {
            depth += 1; length += 1; rest = rest.dropFirst()
            if rest.hasPrefix(" ") { length += 1; rest = rest.dropFirst() }
        }
        return (depth, length)
    }

    /// How many leading characters of a quoted line are its marker: "> " is 2, a bare ">" is 1.
    static func quotePrefixLength(_ line: String) -> Int {
        guard line.hasPrefix(">") else { return 0 }
        return line.hasPrefix("> ") ? 2 : 1
    }

    /// Current Gmail writes both classes (founder, live 2026-09-30; 23 stored Gmail messages do).
    static let gmailQuoteOpen = "<div class=\"gmail_quote gmail_quote_container\">"
    static let gmailAttrOpen = "<div dir=\"ltr\" class=\"gmail_attr\">"
    static let blockquoteOpen = "<blockquote class=\"gmail_quote\" style=\"margin:0px 0px 0px 0.8ex;border-left:1px solid rgb(204,204,204);padding-left:1ex\">"
    /// The container of a quote answered inline. The reading pane does not trim a message holding
    /// exactly this tag (`EmailQuoteFold`, GRE-275).
    static let inlineQuoteOpen = "<div data-fw-inline=\"1\">"
    /// The same blockquote without Gmail's class, for a quote answered inline.
    static let inlineBlockquoteOpen = "<blockquote style=\"margin:0px 0px 0px 0.8ex;border-left:1px solid rgb(204,204,204);padding-left:1ex\">"

    /// A line that reads as the quote's attribution ("On … wrote:"), by the same words `ComposeModel`
    /// writes and finds it by. Anything else at the top of the quote is the user's own line (founder,
    /// 2026-10-02: a deleted attribution made the next line the gmail_attr).
    static func isAttribution(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix(ComposeModel.attributionPrefix) && t.hasSuffix(ComposeModel.attributionSuffix)
    }

    /// Whether the user wrote their own (non-empty) lines inside the quote, after its attribution.
    static func hasInlineReplies(_ pieces: [String], from quoteStart: Int) -> Bool {
        var location = 0, sawAttribution = false
        for piece in pieces {
            defer { location += (piece as NSString).length + 1 }
            guard location >= quoteStart else { continue }
            let prefix = quotePrefixLength(piece)
            if !sawAttribution { sawAttribution = true; if prefix == 0 && isAttribution(piece) { continue } }
            if prefix == 0, !piece.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        }
        return false
    }

    static func html(from attributed: NSAttributedString) -> String {
        let string = attributed.string
        let pieces = string.components(separatedBy: "\n")
        var out = ""
        var location = 0
        var openList: String? = nil
        let quoteStart = Self.quoteStart(in: attributed)
        var inQuote = false, sawAttribution = false
        var openQuotes = 0   // nested blockquotes open, one per quote level
        var ownQuote = false // the user's own blockquote is open (GRE-551)
        // A quote the user answered INLINE is not marked as Gmail's quote (review, 2026-09-30): Gmail
        // and Farnsworth's reading pane both fold a `gmail_quote` away, answers and all. Its quoted
        // lines keep their bar through the inline style alone.
        let inline = quoteStart.map { Self.hasInlineReplies(pieces, from: $0) } ?? false
        let quoteOpen = inline ? Self.inlineQuoteOpen : Self.gmailQuoteOpen
        let attrOpen = inline ? "<div dir=\"ltr\">" : Self.gmailAttrOpen
        let blockOpen = inline ? Self.inlineBlockquoteOpen : Self.blockquoteOpen
        for piece in pieces {
            let length = (piece as NSString).length
            let range = NSRange(location: location, length: length)
            if let quoteStart, location >= quoteStart {
                // Gmail's quote (app/compose-quote-design.md §3): the attribution, then the quoted lines
                // in a blockquote with one ">" level removed, the user's own lines between them outside it.
                if let o = openList { out += "</\(o)>"; openList = nil }
                if ownQuote { out += "</blockquote>"; ownQuote = false }
                if !inQuote { out += quoteOpen; inQuote = true }
                let prefix = Self.quotePrefixLength(piece)
                if !sawAttribution && prefix == 0 && Self.isAttribution(piece) {
                    sawAttribution = true
                    out += attrOpen + renderParagraph(attributed, range: range, stripMarker: false) + "<br></div>"
                } else if prefix > 0 {
                    sawAttribution = true
                    // One blockquote per level, as Gmail nests them; every marker comes off the text.
                    let level = Self.quoteDepth(piece)
                    while openQuotes < level.depth { out += blockOpen; openQuotes += 1 }
                    while openQuotes > level.depth { out += "</blockquote>"; openQuotes -= 1 }
                    let inner = renderParagraph(attributed, range: NSRange(location: range.location + level.length,
                                                                          length: range.length - level.length), stripMarker: false)
                    out += inner.isEmpty ? "<div><br></div>" : "<div>\(inner)</div>"
                } else {
                    while openQuotes > 0 { out += "</blockquote>"; openQuotes -= 1 }
                    let inner = renderParagraph(attributed, range: range, stripMarker: false)
                    out += inner.isEmpty ? "<div><br></div>" : "<div>\(inner)</div>"
                }
                location += length + 1
                continue
            }
            let rawKind = (length > 0) ? attributed.attribute(.fwListKind, at: range.location, effectiveRange: nil) as? String : nil
            // Belt-and-suspenders on outgoing HTML: only ever emit "ul"/"ol" as a tag name; any other
            // value falls back to a plain <div> rather than an unescaped/unvalidated tag.
            let kind = (rawKind == "ul" || rawKind == "ol") ? rawKind : nil
            // The user's own quote (GRE-551) is a run of paragraphs, opened and closed outside any list.
            // A blank line is read at its own newline, which carries the mark when it sits inside a quoted
            // run, so the run stays one blockquote (chain review, 2026-11-03).
            let quoted = kind == nil && BlockQuote.isQuoted(attributed, at: range.location)
                && (length > 0 || BlockQuote.continues(attributed, afterBlankAt: range.location))
            if kind != openList || quoted != ownQuote {
                if let o = openList { out += "</\(o)>"; openList = nil }
                if quoted != ownQuote { out += quoted ? BlockQuote.open : "</blockquote>"; ownQuote = quoted }
                if let k = kind { out += "<\(k)>" }
                openList = kind
            }
            // Alignment is a PARAGRAPH property, so it goes on the block and not on the runs inside
            // it (GRE-201). The value can only ever be one of four words written in `TextAlignment`;
            // nothing the user types can reach a `style=` attribute.
            let style = (length > 0)
                ? attributed.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
                : nil
            // Indent too (GRE-548): a level from a closed range, so the margin is ours, never the text's.
            // Not on a list item, whose hanging indent is its own.
            var blockStyles: [String] = []
            if let css = TextAlignment.of(style).css { blockStyles.append("text-align:\(css)") }
            if kind == nil, length > 0,
               let level = attributed.attribute(.fwIndent, at: range.location, effectiveRange: nil) as? Int, level > 0 {
                blockStyles.append("margin-left:\(Int(ParagraphIndent.step) * min(level, ParagraphIndent.maxLevel))px")
            }
            let align = blockStyles.isEmpty ? "" : " style=\"\(blockStyles.joined(separator: ";"))\""
            if kind != nil {
                out += "<li\(align)>\(renderParagraph(attributed, range: range, stripMarker: true))</li>"
            } else {
                let inner = renderParagraph(attributed, range: range, stripMarker: false)
                out += inner.isEmpty ? "<div\(align)><br></div>" : "<div\(align)>\(inner)</div>"
            }
            location += length + 1
        }
        while openQuotes > 0 { out += "</blockquote>"; openQuotes -= 1 }
        if inQuote { out += "</div>" }
        if let o = openList { out += "</\(o)>" }
        if ownQuote { out += "</blockquote>" }
        return out
    }

    /// The text as typed, with each photo inside it written as "[image: name]", as Gmail writes it in
    /// the plain alternative (GRE-546); any other attachment character is dropped.
    /// A paragraph the user quoted (GRE-551) starts with "> ", as a quote reads in plain text.
    static func plainText(from attributed: NSAttributedString) -> String {
        var marked = attributed
        var hasQuote = false
        attributed.enumerateAttribute(.fwBlockQuote, in: NSRange(location: 0, length: attributed.length)) { value, _, stop in
            if (value as? Bool) == true { hasQuote = true; stop.pointee = true }
        }
        if hasQuote {
            let copy = NSMutableAttributedString(attributedString: attributed)
            let ns = attributed.string as NSString
            var starts: [(at: Int, blank: Bool)] = []
            ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byParagraphs, .substringNotRequired]) { _, para, _, _ in
                // `isQuoted` first: it is false past the end, where reading another attribute would trap.
                if BlockQuote.isQuoted(attributed, at: para.location),
                   attributed.attribute(.fwListKind, at: para.location, effectiveRange: nil) == nil,
                   para.length > 0 || BlockQuote.continues(attributed, afterBlankAt: para.location) {
                    starts.append((para.location, para.length == 0))
                }
            }
            // A blank quoted line is ">" alone, as mail clients write it.
            for start in starts.reversed() { copy.insert(NSAttributedString(string: start.blank ? ">" : "> "), at: start.at) }
            marked = copy
        }
        return plainLines(from: marked)
    }

    private static func plainLines(from attributed: NSAttributedString) -> String {
        guard attributed.containsAttachments else { return attributed.string }
        var out = ""
        let ns = attributed.string as NSString
        attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            if let image = value as? InlinePhotoAttachment {
                out += String(repeating: "[image: \(image.inline.filename)]", count: range.length)
            } else if value == nil {
                out += ns.substring(with: range)
            }
        }
        return out
    }

    /// Every photo inside the text, in order, once each (GRE-546): what each write sends inline beside
    /// the HTML that shows it.
    static func inlineImages(in attributed: NSAttributedString) -> [InlinePhoto] {
        var seen = Set<String>(), out: [InlinePhoto] = []
        attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
            if let image = (value as? InlinePhotoAttachment)?.inline, seen.insert(image.contentID).inserted {
                out.append(image)
            }
        }
        return out
    }

    /// A photo inside the text, by its `cid:`. `width` is its pixel width, so a client shows it at the
    /// size chosen; `max-width` keeps it inside a narrow reading pane. Every value is ours or escaped.
    static func imageTag(_ image: InlinePhoto) -> String {
        "<img src=\"cid:\(escapeAttr(image.contentID))\" alt=\"\(escapeAttr(image.filename))\" "
            + "width=\"\(image.pixelWidth)\" style=\"max-width:100%\">"
    }

    /// Splits the editor at the quoted original, so a signature can be placed between the two
    /// (GRE-199). Returns the whole thing as `typed` when there is no quote.
    ///
    /// The boundary is the FIRST character carrying `fwQuote`. Everything from there on is the quote,
    /// including anything the user typed inside it: a reply that interleaves commentary among the
    /// quoted lines then keeps that commentary in the quoted half, which is where they put it.
    static func splitAtQuote(_ attributed: NSAttributedString) -> (typed: NSAttributedString,
                                                                  quoted: NSAttributedString?) {
        let whole = NSRange(location: 0, length: attributed.length)
        var start: Int?
        attributed.enumerateAttribute(.fwQuote, in: whole) { value, range, stop in
            if value != nil { start = range.location; stop.pointee = true }
        }
        guard let start, start <= attributed.length else { return (attributed, nil) }
        return (attributed.attributedSubstring(from: NSRange(location: 0, length: start)),
                attributed.attributedSubstring(from: NSRange(location: start,
                                                             length: attributed.length - start)))
    }

    private static func renderParagraph(_ attributed: NSAttributedString, range: NSRange, stripMarker: Bool) -> String {
        guard range.length > 0 else { return "" }
        var out = ""
        attributed.enumerateAttributes(in: range, options: []) { attrs, runRange, _ in
            if stripMarker, (attrs[.fwListMarker] as? Bool) == true { return }   // drop the "•\t"/"1.\t" run
            // A photo inside the text (GRE-546), once per character of the run; any other attachment
            // character is dropped rather than sent as U+FFFC.
            if let attachment = attrs[.attachment] {
                if let image = attachment as? InlinePhotoAttachment {
                    out += String(repeating: imageTag(image.inline), count: runRange.length)
                }
                return
            }
            let text = (attributed.string as NSString).substring(with: runRange)
            out += wrap(escapeText(text), attrs: attrs)
        }
        return out
    }

    private static func wrap(_ escaped: String, attrs: [NSAttributedString.Key: Any]) -> String {
        var s = escaped
        let font = attrs[.font] as? NSFont
        // Innermost, so bold and italic wrap around it rather than inside it. `<code>` carries the
        // MEANING; a bare `font-family` would only carry the look.
        if CodeStyle.isCode(font) { s = "<code>\(s)</code>" }
        // Only when it differs from the body's own size, or every run in every message we send
        // carries a redundant style attribute. The size comes from a closed set (`TextSize`), never
        // from the font's raw point value, so nothing arbitrary reaches the attribute.
        // One span for every inline style the run has (GRE-548), each from a closed set: the size, the
        // font, the colour and the highlight are the user's CHOICE, recorded on an `fw…` attribute,
        // never a value read back off the text.
        var styles: [String] = []
        let size = TextSize.of(font)
        if size != .normal { styles.append("font-size:\(Int(size.points))px") }
        if !CodeStyle.isCode(font), let raw = attrs[.fwFontFamily] as? String,
           let css = FontFamily(rawValue: raw)?.css { styles.append("font-family:\(css)") }
        if let raw = attrs[.fwTextColor] as? String, let color = TextColor(rawValue: raw) { styles.append("color:\(color.hex)") }
        if let raw = attrs[.fwHighlight] as? String, let mark = Highlight(rawValue: raw) {
            styles.append("background-color:\(mark.hex)")
        }
        if !styles.isEmpty { s = "<span style=\"\(styles.joined(separator: ";"))\">\(s)</span>" }
        if let font {
            let t = font.fontDescriptor.symbolicTraits
            if t.contains(.italic) { s = "<i>\(s)</i>" }
            if t.contains(.bold) { s = "<b>\(s)</b>" }
        }
        if let raw = attrs[.underlineStyle] as? Int, raw != 0 { s = "<u>\(s)</u>" }
        if let raw = attrs[.strikethroughStyle] as? Int, raw != 0 { s = "<s>\(s)</s>" }
        if let link = attrs[.link] {
            let url = (link as? URL)?.absoluteString ?? (link as? String) ?? ""
            if isSafeHref(url) {
                s = "<a href=\"\(escapeAttr(url))\">\(s)</a>"
            }
        }
        return s
    }

    /// Only http/https/mailto/tel schemes may become an `<a href>`. This HTML is sent in
    /// outgoing mail, so a `javascript:`/`data:`/schemeless link is dropped (text kept, no tag)
    /// rather than emitted.
    private static func isSafeHref(_ url: String) -> Bool {
        guard let colonIndex = url.firstIndex(of: ":") else { return false }
        let scheme = url[url.startIndex..<colonIndex].lowercased()
        return ["http", "https", "mailto", "tel"].contains(scheme)
    }

    private static func escapeText(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
    private static func escapeAttr(_ s: String) -> String {
        escapeText(s).replacingOccurrences(of: "\"", with: "&quot;")
    }
}

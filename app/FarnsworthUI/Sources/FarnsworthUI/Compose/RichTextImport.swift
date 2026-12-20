import AppKit

/// A received or saved HTML body as the editor holds it, photos in place (GRE-546): what a reopened
/// draft with photos inside its text opens as, instead of its plain part, which has no photos.
///
/// The text is exactly `PlainText.quotable`'s (block breaks, one "> " per quote level, entities
/// decoded; a draft's own blank lines kept), so a reopened draft reads as it did before photos
/// existed; each `<img src="cid:…">` becomes the photo of that Content-ID at its place. Formatting is not carried, as it is not today.
enum RichTextImport {
    struct Result {
        let text: NSAttributedString
        /// Content-IDs the HTML shows that `photos` does not have.
        let missing: Set<String>
    }

    /// Private-use markers that cannot occur in mail text, wrapped round each photo's index.
    private static let open: Character = "\u{F8F0}", close: Character = "\u{F8F1}"

    /// `quoting`: the html is someone else's email being quoted (GRE-550), so a document with a
    /// stylesheet gives no photos at all (a rule there can hide any of them, and this cannot evaluate
    /// it), only its words. A reopened draft (`quoting` false) is the user's own.
    ///
    /// `drawn`, when the reading pane could say (GRE-553, `EmailVisiblePhotos`): the photos it drew. A
    /// photo must pass BOTH: the view sees hidden ancestors the HTML rules cannot, and the HTML rules
    /// shut out style sheets, whose pseudo-elements and shadows can cover a photo without the view's
    /// hit test seeing it (security review, 2026-11-03).
    static func attributed(html: String, photos: [String: InlinePhoto], quoting: Bool = false,
                           drawn: Set<String>? = nil) -> Result {
        var order: [String] = []
        let marked = replacingImages(in: html, quoting: quoting, drawn: drawn) { cid in
            order.append(cid)
            return "\(open)\(order.count - 1)\(close)"
        }
        let text = PlainText.quotable(html: marked, keepingBlankLines: !quoting)
        let out = NSMutableAttributedString()
        var missing = Set<String>()
        var buffer = "", index = "", inMarker = false
        func flush() { if !buffer.isEmpty { out.append(NSAttributedString(string: buffer)); buffer = "" } }
        for ch in text {
            if ch == open { inMarker = true; index = ""; continue }
            if inMarker {
                if ch == close {
                    inMarker = false
                    guard let i = Int(index), i < order.count else { continue }
                    if let photo = photos[order[i]] {
                        flush()
                        out.append(InlinePhotoAttachment.string(for: photo))
                    } else {
                        missing.insert(order[i])
                    }
                } else { index.append(ch) }
                continue
            }
            buffer.append(ch)
        }
        flush()
        return Result(text: out, missing: missing)
    }

    /// Every Content-ID an HTML body shows by `cid:`, in order.
    static func contentIDs(in html: String, quoting: Bool = false, drawn: Set<String>? = nil) -> [String] {
        var ids: [String] = []
        _ = replacingImages(in: html, quoting: quoting, drawn: drawn) { ids.append($0); return "" }
        return ids
    }

    /// `html` with each `<img>` whose `src` is a `cid:` replaced by `replacement(cid)`; any other
    /// `<img>` (a remote picture) is left for `quotable` to drop, as it always has.
    ///
    /// Only a photo the reading pane SHOWS (security reviews, 2026-11-03, the M1 class: a quote must
    /// not re-send what the reader never saw). The images are found by `HTMLScan`, which reads the
    /// markup as a browser's tokenizer does, so an `<img>` inside a comment, an attribute value or a
    /// `<style>`/`<script>`/`<textarea>`… is not one; the attribute must be exactly `src`; and a photo
    /// whose own tag may hide it (`isHidden`) is dropped. A hidden ANCESTOR is not seen, as hidden text
    /// is not seen by `quotable` either; the quote opens folded and shows what it carries unfolded.
    /// When the reading pane said which photos it drew (`drawn`, GRE-553), a photo it did not draw is
    /// dropped too, which covers hidden ancestors.
    private static func replacingImages(in html: String, quoting: Bool, drawn: Set<String>?,
                                        _ replacement: (String) -> String) -> String {
        let scan = HTMLScan(html)
        var out = "", last = 0
        for image in scan.images {
            out += scan.text(last..<image.range.lowerBound)
            let raw = scan.text(image.range)
            if let src = image.attributes["src"], src.lowercased().hasPrefix("cid:") {
                let cid = String(src.dropFirst(4))
                let id = cid.removingPercentEncoding ?? cid
                let shown = !(quoting && scan.mayHide) && !isHidden(image.attributes, tag: raw) && (drawn?.contains(id) ?? true)
                if shown { out += replacement(id) }
            } else {
                out += raw
            }
            last = image.range.upperBound
        }
        return out + scan.text(last..<scan.chars.count)
    }

    /// Whether a photo may be hidden, failing CLOSED (security review, 2026-11-03, third pass): its
    /// style may only use what a photo in a letter uses (size, border, padding, margin, alignment,
    /// float), each with a value read for certain; any other property, any value this cannot read
    /// (`calc()`, `var()`, an escape, a negative margin, opacity other than 1), or a size under two
    /// pixels, and it is treated as hidden. A list of ways to hide can never be complete; this is a
    /// list of what is allowed.
    static func isHidden(_ attrs: [String: String], tag: String) -> Bool {
        if attrs["hidden"] != nil { return true }   // a boolean attribute: present, with no value
        // A browser shows `srcset` in place of `src` (sixth review), so the picture on screen may not
        // be the cid: one.
        if attrs["srcset"] != nil || attrs["sizes"] != nil { return true }
        for dimension in ["width", "height"] {
            if let value = attrs[dimension], !Self.isVisibleLength(value) { return true }
        }
        let style = attrs["style"] ?? ""
        if style.contains("\\") { return true }   // a CSS escape could spell anything
        for (property, value) in Self.declarations(style) {
            switch property {
            case "width", "height", "max-width", "max-height", "min-width", "min-height":
                if value != "auto", value != "none", !Self.isVisibleLength(value) { return true }
            case "opacity":
                if value != "1" { return true }
            case "display":
                if !["inline", "block", "inline-block"].contains(value) { return true }
            case "margin", "margin-top", "margin-right", "margin-bottom", "margin-left":
                if value.contains("-") || !Self.isPlainValue(value) || Self.exceeds(value, 200) { return true }
            case "vertical-align", "float", "object-fit", "text-align", "border-radius", "cursor":
                if !Self.isPlainValue(value) { return true }
            default:
                if property.hasPrefix("border") || property.hasPrefix("padding") || property.hasPrefix("outline") {
                    // Capped, so a huge padding or border cannot push the picture out of sight.
                    if !Self.isPlainValue(value) || Self.exceeds(value, 200) { return true }
                } else {
                    return true
                }
            }
        }
        return false
    }

    /// Whether any number in `value` is over `limit`.
    private static func exceeds(_ value: String, _ limit: Double) -> Bool {
        value.split(whereSeparator: { !($0.isNumber || $0 == ".") }).contains { (Double($0) ?? 0) > limit }
    }

    /// A value made only of words, plain numbers with ordinary units, `#` colours and spaces: no
    /// function, no variable, nothing this has to evaluate.
    private static func isPlainValue(_ value: String) -> Bool {
        value.range(of: #"^[a-z0-9.#%\s,]*$"#, options: .regularExpression) != nil && !value.contains("e-")
    }

    /// A length read for certain (a plain number, optionally px, %, pt, em, in, cm or mm) that is at
    /// least two pixels on screen. Anything else is not visible for this purpose.
    static func isVisibleLength(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard let m = value.range(of: #"^([0-9]+(?:\.[0-9]+)?)(px|%|pt|em|in|cm|mm)?$"#, options: .regularExpression),
              m.lowerBound == value.startIndex else { return false }
        let unit = value.drop { $0.isNumber || $0 == "." }
        guard let n = Double(value.prefix(value.count - unit.count)) else { return false }
        let pixels: Double = switch unit {
        case "", "px": n
        case "%": n * 4            // of a narrow pane: 1% is several pixels
        case "pt": n * 4 / 3
        case "em": n * 16
        case "in": n * 96
        case "cm": n * 96 / 2.54
        case "mm": n * 96 / 25.4
        default: 0
        }
        return pixels >= 2
    }

    /// A style attribute's declarations as (property, value), lowercased, with comments, every kind of
    /// whitespace and `!important` taken out.
    static func declarations(_ style: String) -> [(String, String)] {
        let flat = style.lowercased()
            .replacingOccurrences(of: #"/\*[\s\S]*?(?:\*/|$)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "!important", with: "")
            .components(separatedBy: .whitespacesAndNewlines).joined(separator: " ")
        return flat.split(separator: ";").compactMap { decl in
            let parts = decl.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && !parts[0].isEmpty ? (parts[0], parts[1]) : nil
        }
    }
}

/// HTML read as a browser's tokenizer reads it, for the one thing `RichTextImport` needs: which
/// `<img>` tags are real elements, with their attributes, and whether the document holds anything
/// that could hide one where this cannot follow (security reviews, 2026-11-03, fourth and fifth
/// passes). Over Unicode scalars, with HTML's own whitespace (tab, LF, FF, CR, space) and ASCII
/// letters only starting a tag name. Comments end at `-->` or `--!>`, at once for `<!-->` and
/// `<!--->`, and at the end of input when unterminated; `<!…>`, `<?…>` and `</` followed by a
/// non-letter are bogus comments to the next `>` (`</>` is dropped); attribute values honour their
/// quotes; raw-text elements end only at `</name` followed by whitespace, `/` or `>`, and
/// `<plaintext>` runs to the end.
///
/// `mayHide` fails CLOSED for a quote: any stylesheet, any element outside `ordinary` (raw-text and
/// template elements, `<svg>`, `<math>`, `<picture>`, `<object>`, `<details>`…) or CDATA. Gmail and
/// Apple Mail photos come without any of these; a quote of anything else carries its words only.
struct HTMLScan {
    struct Tag {
        let range: Range<Int>
        let attributes: [String: String]
    }
    let chars: [Unicode.Scalar]
    private(set) var images: [Tag] = []
    /// A `<style>` element, or a `<link rel=stylesheet>`, outside comments and raw text.
    private(set) var hasStylesheet = false
    /// Anything this tokenizer cannot follow exactly as a browser would (see the type's note).
    private(set) var hasForeignOrRawText = false
    var mayHide: Bool { hasStylesheet || hasForeignOrRawText }

    /// The elements of ordinary mail: text, links, formatting, lists, tables, quotes and images.
    static let ordinary: Set<String> = ["html", "head", "body", "meta", "div", "p", "span", "br", "wbr", "a", "b", "strong",
                                        "i", "em", "u", "s", "strike", "del", "ins", "font", "small", "big", "sub", "sup",
                                        "center", "blockquote", "q", "cite", "ul", "ol", "li", "dl", "dt", "dd", "table",
                                        "thead", "tbody", "tfoot", "tr", "td", "th", "caption", "col", "colgroup", "img",
                                        "hr", "h1", "h2", "h3", "h4", "h5", "h6", "pre", "code", "tt", "kbd", "samp",
                                        "abbr", "address", "mark", "time", "o:p", "base"]

    private static let rawText: Set<String> = ["script", "style", "textarea", "title", "template", "noscript",
                                               "xmp", "iframe", "noembed", "noframes", "plaintext"]

    static func isSpace(_ c: Unicode.Scalar) -> Bool { [0x09, 0x0A, 0x0C, 0x0D, 0x20].contains(c.value) }
    static func isASCIILetter(_ c: Unicode.Scalar) -> Bool { (0x41...0x5A).contains(c.value) || (0x61...0x7A).contains(c.value) }

    init(_ html: String) {
        chars = Array(html.unicodeScalars)
        var i = 0
        let n = chars.count
        while i < n {
            guard chars[i] == "<" else { i += 1; continue }
            if matches("<!--", at: i) {
                let body = i + 4
                if matches(">", at: body) { i = body + 1; continue }
                if matches("->", at: body) { i = body + 2; continue }
                var j = body
                while j < n, !matches("-->", at: j), !matches("--!>", at: j) { j += 1 }
                i = j >= n ? n : j + (matches("-->", at: j) ? 3 : 4)
                continue
            }
            if matchesCaseless("<![cdata[", at: i) { hasForeignOrRawText = true }
            let next: Unicode.Scalar? = i + 1 < n ? chars[i + 1] : nil
            if next == "!" || next == "?" || (next == "/" && !(i + 2 < n && Self.isASCIILetter(chars[i + 2]))) {
                if next == "/", i + 2 < n, chars[i + 2] == ">" { i += 3; continue }   // `</>`: dropped
                var j = i + 2
                while j < n, chars[j] != ">" { j += 1 }
                i = min(n, j + 1)
                continue
            }
            guard let first = next, Self.isASCIILetter(first) || first == "/" else { i += 1; continue }
            let (name, closing, attributes, end) = tag(at: i)
            if !closing {
                if name == "img" { images.append(Tag(range: i..<end, attributes: attributes)) }
                if name == "style" { hasStylesheet = true }
                if name == "link", attributes["rel"]?.lowercased().contains("stylesheet") == true { hasStylesheet = true }
                // An ALLOW-list of the elements mail is written in (seventh review): anything else can
                // replace or hide its children (<picture>, <object>, <details>, <select>, <svg>…), and
                // a quote of a document using one carries its words only.
                if !Self.ordinary.contains(name) { hasForeignOrRawText = true }
                if Self.rawText.contains(name) {
                    hasForeignOrRawText = true
                    if name == "plaintext" { i = n; continue }
                    var j = end
                    while j < n, !isEndTag(name, at: j) { j += 1 }
                    i = j
                    continue
                }
            }
            i = end
        }
    }

    /// `</name` followed by whitespace, `/` or `>`, as HTML ends a raw-text element.
    private func isEndTag(_ name: String, at i: Int) -> Bool {
        guard matchesCaseless("</\(name)", at: i) else { return false }
        let after = i + 2 + name.unicodeScalars.count
        return after >= chars.count || Self.isSpace(chars[after]) || chars[after] == "/" || chars[after] == ">"
    }

    private func matches(_ s: String, at i: Int) -> Bool {
        let p = Array(s.unicodeScalars)
        guard i + p.count <= chars.count else { return false }
        return Array(chars[i..<(i + p.count)]) == p
    }

    private func matchesCaseless(_ s: String, at i: Int) -> Bool {
        let p = Array(s.lowercased().unicodeScalars)
        guard i + p.count <= chars.count else { return false }
        for (k, c) in p.enumerated() {
            var v = chars[i + k].value
            if (0x41...0x5A).contains(v) { v += 0x20 }
            if v != c.value { return false }
        }
        return true
    }

    /// The text of `range`, for rebuilding the document around the photos.
    func text(_ range: Range<Int>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: chars[range])
        return String(view)
    }

    /// The tag starting at `start` (`<`): its lowercased name, whether it closes, its attributes (the
    /// first of a repeated name wins; a bare attribute has the value ""), and where it ends.
    private func tag(at start: Int) -> (String, Bool, [String: String], Int) {
        let n = chars.count
        var i = start + 1
        let closing = chars[i] == "/"
        if closing { i += 1 }
        var name = String.UnicodeScalarView()
        while i < n, !Self.isSpace(chars[i]), chars[i] != "/", chars[i] != ">" { name.append(chars[i]); i += 1 }
        var attributes: [String: String] = [:]
        while i < n {
            while i < n, Self.isSpace(chars[i]) || chars[i] == "/" { i += 1 }
            if i >= n { break }
            if chars[i] == ">" { i += 1; break }
            var key = String.UnicodeScalarView()
            // An attribute name may begin with `=`, as in HTML; it then reads to the next delimiter.
            repeat { key.append(chars[i]); i += 1 } while i < n && !Self.isSpace(chars[i]) && chars[i] != "=" && chars[i] != ">" && chars[i] != "/"
            while i < n, Self.isSpace(chars[i]) { i += 1 }
            var value = String.UnicodeScalarView()
            if i < n, chars[i] == "=" {
                i += 1
                while i < n, Self.isSpace(chars[i]) { i += 1 }
                if i < n, chars[i] == "\"" || chars[i] == "'" {
                    let quote = chars[i]; i += 1
                    while i < n, chars[i] != quote { value.append(chars[i]); i += 1 }
                    if i < n { i += 1 }
                } else {
                    while i < n, !Self.isSpace(chars[i]), chars[i] != ">" { value.append(chars[i]); i += 1 }
                }
            }
            let lower = String(key).lowercased()
            if !lower.isEmpty, attributes[lower] == nil { attributes[lower] = HTMLEntities.decode(String(value)) }
        }
        return (String(name).lowercased(), closing, attributes, min(i, n))
    }
}

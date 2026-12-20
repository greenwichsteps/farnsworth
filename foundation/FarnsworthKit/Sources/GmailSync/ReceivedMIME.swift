import Foundation
import Compose
import GmailAPI

public struct ParsedAttachment: Equatable, Sendable {
    public let attachmentId: String
    public let filename: String?
    public let mimeType: String?
    public let size: Int?
    public init(attachmentId: String, filename: String? = nil, mimeType: String? = nil, size: Int? = nil) {
        self.attachmentId = attachmentId; self.filename = filename; self.mimeType = mimeType; self.size = size
    }
}

/// An image the HTML body embeds by `cid:` (GRE-188 §5.1): an `image/*` part with a `Content-ID`.
public struct ParsedInlineImage: Equatable, Sendable {
    /// Where the bytes are: already inside the `format=full` response, or behind `attachments.get`.
    public enum Source: Equatable, Sendable {
        case data(Data)
        case attachment(id: String)
    }

    /// The `Content-ID` with surrounding whitespace and one pair of angle brackets removed, which is the
    /// form a `cid:` URL in the body uses.
    public let contentId: String
    /// Lowercased, as the reading pane's type allowlist compares it.
    public let mimeType: String
    /// The part's declared size, when Gmail reports one, so an oversized part can be skipped unfetched.
    public let size: Int?
    public let source: Source

    public init(contentId: String, mimeType: String, size: Int?, source: Source) {
        self.contentId = contentId; self.mimeType = mimeType; self.size = size; self.source = source
    }
}

/// The invitation part of a message (GRE-382): inline text, or an `.ics` file behind `attachments.get`.
public enum ParsedCalendar: Equatable, Sendable {
    case text(String)
    case attachment(id: String)
}

public struct ParsedBody: Equatable, Sendable {
    public let plain: String?
    public let html: String?
    public let attachments: [ParsedAttachment]
    public let inlineImages: [ParsedInlineImage]
    /// The first `text/calendar` part anywhere in the tree. Never a body segment.
    public let calendar: ParsedCalendar?
    public init(plain: String?, html: String?, attachments: [ParsedAttachment],
                inlineImages: [ParsedInlineImage] = [], calendar: ParsedCalendar? = nil) {
        self.plain = plain; self.html = html; self.attachments = attachments; self.inlineImages = inlineImages
        self.calendar = calendar
    }
}

/// Pure parser: a Gmail `format=full` part tree -> plain/html bodies + attachment refs.
/// Mirrors the pure wire->domain `MessageMapper`.
public enum ReceivedMIME {
    public static func parse(_ root: GmailMessagePart) -> ParsedBody {
        var acc = Accumulator()
        let body = combined(walk(root, into: &acc))
        return ParsedBody(plain: body.plain, html: body.html, attachments: acc.attachments,
                          inlineImages: acc.inlineImages, calendar: acc.calendar)
    }

    private struct Accumulator {
        var attachments: [ParsedAttachment] = []
        var inlineImages: [ParsedInlineImage] = []
        var calendar: ParsedCalendar?
    }

    /// One piece of the body as the reader sees it, in either or both forms. A leaf text part has one
    /// form; a `multipart/alternative` has both, because its children are the SAME content twice.
    private struct Segment {
        var plain: String?
        var html: String?
    }

    /// The body's pieces in document order (GRE-540). Every multipart but `alternative` is a SEQUENCE:
    /// a `multipart/mixed` can carry several inline bodies (a forward, an attachment between two text
    /// parts, a list footer added as its own part) and Gmail shows them all, in order. Keeping only the
    /// first text/html and first text/plain anywhere in the tree, as before, dropped the rest.
    private static func walk(_ part: GmailMessagePart, into acc: inout Accumulator) -> [Segment] {
        // Checked before the attachment test, which returns. A named inline image is both: its bytes
        // render in the body, and it keeps the download chip it had before GRE-188 (§5.1).
        if let image = inlineImage(part) { acc.inlineImages.append(image) }
        // GRE-382: the FIRST invitation part wins, wherever it sits (inside `alternative` too). An inline
        // one is never body text; a file still gets its download chip from the attachment test below.
        if isCalendar(part) {
            if acc.calendar == nil {
                if let id = part.body?.attachmentId { acc.calendar = .attachment(id: id) }
                else if let text = decodeText(part) { acc.calendar = .text(text) }
            }
            if !isAttachment(part) { return [] }
        }
        if isAttachment(part) {
            let id = part.body?.attachmentId ?? "inline-\(part.partId ?? "0")"
            acc.attachments.append(ParsedAttachment(attachmentId: id, filename: part.filename,
                                                    mimeType: part.mimeType, size: part.body?.size))
            return []
        }
        let mime = (part.mimeType ?? "").lowercased()
        if mime == "multipart/alternative" {
            // Every child is walked, for the attachments and inline images inside it (an HTML child is
            // often a `multipart/related` carrying its images), but only ONE body comes out: the first
            // child with HTML, and the first child with plain text for the plain form. Appending the
            // plain sibling as well would show the same words twice.
            let children = (part.parts ?? []).map { combined(walk($0, into: &acc)) }
            let plain = children.first { $0.plain != nil }?.plain
            let html = children.first { $0.html != nil }?.html
            return plain == nil && html == nil ? [] : [Segment(plain: plain, html: html)]
        }
        if mime.hasPrefix("multipart/") {
            return (part.parts ?? []).flatMap { walk($0, into: &acc) }
        }
        if mime == "text/plain", let s = decodeText(part) { return [Segment(plain: s, html: nil)] }
        if mime == "text/html", let s = decodeText(part) { return [Segment(plain: nil, html: s)] }
        return []
    }

    /// A sequence of pieces as one body. `plain` joins the pieces that have a plain form; `html` exists
    /// when any piece is HTML, and then a plain-only piece goes in as escaped text so the reading pane's
    /// one document still shows it. A single piece comes back byte-identical (no wrapper, no separator),
    /// so every one-body message parses exactly as it did before GRE-540.
    private static func combined(_ segments: [Segment]) -> Segment {
        let plains = segments.compactMap(\.plain)
        let plain = plains.isEmpty ? nil : plains.joined(separator: "\n")
        guard segments.contains(where: { $0.html != nil }) else { return Segment(plain: plain, html: nil) }
        let html = segments.compactMap { $0.html ?? $0.plain.map(htmlFromPlain) }.joined(separator: "\n")
        return Segment(plain: plain, html: html)
    }

    /// Plain text as HTML: escaped (it is text, never markup), line breaks kept as `<br>`. Foundation has
    /// no such helper; the app's escapers (`RichTextHTML`, `PrintDocument`) are private to a package this
    /// one cannot depend on. `<br>` rather than a `white-space: pre-wrap` style so it does not depend on
    /// what the email view's CSP lets a style attribute do.
    static func htmlFromPlain(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "<br>")
        return "<div>\(escaped)</div>"
    }

    /// `text/calendar` (any parameters, such as `; method=REQUEST`), `application/ics`, or an `.ics` name.
    private static func isCalendar(_ part: GmailMessagePart) -> Bool {
        let type = (part.mimeType ?? "").lowercased().split(separator: ";").first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return type == "text/calendar" || type == "application/ics"
            || (part.filename ?? "").lowercased().hasSuffix(".ics")
    }

    /// A part is an attachment iff it has a non-empty filename or a body.attachmentId.
    /// (Text body parts carry inline `body.data` and no attachmentId, so they are not misclassified.)
    private static func isAttachment(_ part: GmailMessagePart) -> Bool {
        (part.filename.map { !$0.isEmpty } ?? false) || part.body?.attachmentId != nil
    }

    /// An `image/*` part with a `Content-ID`. Every image type is recorded; which types may be inlined is
    /// the reading pane's decision (`InlineImageHTML`), not the parser's.
    private static func inlineImage(_ part: GmailMessagePart) -> ParsedInlineImage? {
        let mime = (part.mimeType ?? "").lowercased()
        guard mime.hasPrefix("image/"), let raw = header(part, "content-id") else { return nil }
        let contentId = contentID(fromHeader: raw)
        guard !contentId.isEmpty else { return nil }
        let size = part.body?.size
        if let attachmentId = part.body?.attachmentId {
            return ParsedInlineImage(contentId: contentId, mimeType: mime, size: size,
                                     source: .attachment(id: attachmentId))
        }
        guard let data64 = part.body?.data, let bytes = Data(base64URLEncoded: data64) else { return nil }
        return ParsedInlineImage(contentId: contentId, mimeType: mime, size: size, source: .data(bytes))
    }

    /// `<ii_1a07>` becomes `ii_1a07`: surrounding whitespace first, then one pair of angle brackets.
    static func contentID(fromHeader raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.hasPrefix("<"), trimmed.hasSuffix(">") else { return trimmed }
        return String(trimmed.dropFirst().dropLast())
    }

    private static func decodeText(_ part: GmailMessagePart) -> String? {
        guard let data64 = part.body?.data, let bytes = Data(base64URLEncoded: data64) else { return nil }
        let enc = encoding(for: charsetOf(part) ?? "utf-8")
        return String(data: bytes, encoding: enc) ?? String(data: bytes, encoding: .utf8)
    }

    private static func header(_ part: GmailMessagePart, _ name: String) -> String? {
        part.headers?.first { $0.name.lowercased() == name }?.value
    }

    private static func charsetOf(_ part: GmailMessagePart) -> String? {
        guard let ct = header(part, "content-type") else { return nil }
        for comp in ct.split(separator: ";") {
            let kv = comp.trimmingCharacters(in: .whitespaces)
            if kv.lowercased().hasPrefix("charset=") {
                return String(kv.dropFirst("charset=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
        }
        return nil
    }

    private static func encoding(for charset: String) -> String.Encoding {
        switch charset.lowercased() {
        case "utf-8", "utf8": return .utf8
        case "iso-8859-1", "latin1", "latin-1": return .isoLatin1
        case "us-ascii", "ascii": return .ascii
        case "utf-16": return .utf16
        case "windows-1252", "cp1252": return .windowsCP1252
        default: return .utf8
        }
    }
}

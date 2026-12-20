import Foundation
import CryptoKit

/// One embedded image's bytes, as `InlineImageHTML.rewrite` inlines them.
struct InlineImageBytes: Equatable, Sendable {
    let mimeType: String
    let data: Data
}

/// Rewrites `cid:` image references to `data:` URIs (GRE-188 §6.1), so an embedded image reaches the
/// sandboxed web view with no URL scheme handler and no file URL, both of which the spec rejected.
enum InlineImageHTML {
    /// Raster types only. SVG is excluded: it is a document format even inside `<img>`, and no measured
    /// message needs it. `image/jpg` and `image/pjpeg` are non-standard but real mailers send them for
    /// JPEG; `canonicalType` maps both to the correct IANA type in the emitted `data:` URI.
    static let inlinableTypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp",
                                              "image/bmp", "image/tiff", "image/jpg", "image/pjpeg"]

    /// `src=` followed by a `cid:` URL, double-quoted, single-quoted or unquoted. The lookbehind keeps
    /// `data-src` and similar attributes out. Unlike `BodyFetcher.referencedContentIDs`'s single pattern,
    /// none of these three branches stop at `)`, which is accepted rather than fixed (GRE-188): a quoted
    /// Content-ID containing `)` is malformed and simply renders blank.
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?<![\w-])(src\s*=\s*)(?:"cid:([^"]*)"|'cid:([^']*)'|cid:([^\s>"']+))"#,
        options: [.caseInsensitive])

    /// How many bytes of `data:` URI one document may emit. A reference costs about 20 bytes to write and
    /// emits the whole base64 payload, so one stored image plus many `<img src="cid:a">` references was
    /// unbounded: measured, 3.4 KB of HTML and a 5 MB image produced a 1,333 MB string at 2.5 GB peak RSS,
    /// which is then retained, copied by the sanitizer and handed to WebKit. Past the budget a reference is
    /// left exactly as written, which is already the defined behaviour for an unknown id: it renders blank.
    /// 25 MiB is well clear of real mail, whose images are capped at 10 MB each on the way in (spec §5.2).
    ///
    /// It is per call, and one message is rewritten twice, once for each of its two rendered forms, so a
    /// hostile message can hold 50 MiB across the pair. That is the shape the pane already had (both forms
    /// are retained together, GRE-187); what is new is that each of them is now finite.
    static let budget = 25 * 1_024 * 1_024

    /// The secret every inlined photo's `data:` URI carries in its fragment, with its Content-ID
    /// (`#<mark>.<id>`), so the email view can say which photos it drew (GRE-553, `EmailVisiblePhotos`).
    /// An email cannot claim a photo it hid was drawn by naming its id on another image, since it
    /// cannot write the mark, and a duplicate `src` the sender puts first (which a browser keeps)
    /// carries none. A `data:` URI's fragment is not part of its bytes, so the picture is unchanged.
    ///
    /// One mark per MESSAGE, from a key made fresh each run (security review, 2026-11-03): a mark can
    /// leave the app (a photo copied out of the pane carries its `src`), and a mark that held for every
    /// message would then let a later email forge it. This one is good only in the message it came from,
    /// whose content is already fixed. Stable for that message, so re-rendering an unchanged
    /// conversation produces the same document and reloads nothing.
    static func mark(accountId: String, messageId: String) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Data("\(accountId.utf8.count):\(accountId)\(messageId)".utf8), using: markKey)
        return "fw" + code.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
    private static let markKey = SymmetricKey(size: .bits256)

    /// What follows `#` on a photo's `data:` URI: the mark, a dot, and the Content-ID percent-encoded.
    static func fragment(contentID: String, mark: String) -> String {
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128)))
        allowed.insert(charactersIn: "-._~@")
        return mark + "." + (contentID.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
    }

    /// `image/jpg` and `image/pjpeg` are not real IANA types; the emitted `data:` URI always says
    /// `image/jpeg` for either, since that's what a browser (and WKWebView) actually recognizes.
    private static func canonicalType(_ type: String) -> String {
        switch type {
        case "image/jpg", "image/pjpeg": return "image/jpeg"
        default: return type
        }
    }

    /// `images` is keyed by Content-ID. The id in the HTML is percent-decoded, then looked up EXACTLY
    /// first; only on a miss does it fall back to a case-insensitive lookup, to agree with
    /// `BodyFetcher.referencedContentIDs`, which decides "referenced" case-insensitively. An id with no
    /// image, or an image of a type outside `inlinableTypes`, is left exactly as written and renders blank.
    static func rewrite(html: String, images: [String: InlineImageBytes], mark: String) -> String {
        guard !images.isEmpty, html.range(of: "cid:", options: .caseInsensitive) != nil else { return html }
        // Two stored ids differing only by case is a real possibility (an odd MIME generator), so the
        // map is built once per call, keyed by lowercased id, and used only when an exact match misses.
        // A collision keeps whichever original key sorts first, chosen deterministically by inserting in
        // ascending key order and never overwriting.
        var byLowercasedID: [String: InlineImageBytes] = [:]
        for key in images.keys.sorted() where byLowercasedID[key.lowercased()] == nil {
            byLowercasedID[key.lowercased()] = images[key]
        }
        let ns = html as NSString
        var out = ""
        var cursor = 0
        var emitted = 0
        for match in pattern.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            cursor = match.range.location + match.range.length
            var rawID = ""
            for group in 2...4 where match.range(at: group).location != NSNotFound {
                rawID = ns.substring(with: match.range(at: group))
                break
            }
            let decodedID = rawID.removingPercentEncoding ?? rawID
            let image = images[decodedID] ?? byLowercasedID[decodedID.lowercased()]
            let type = image?.mimeType.lowercased() ?? ""
            guard let image, inlinableTypes.contains(type) else {
                out += ns.substring(with: match.range)
                continue
            }
            // The cost is predicted rather than measured, so a reference past the budget never builds the
            // string it is about to throw away. Base64 of n bytes is exactly ceil(n / 3) * 4 characters,
            // and the suffix is the fragment and the closing quote.
            let prefix = "\"data:\(canonicalType(type));base64,"
            let suffix = "#" + fragment(contentID: decodedID, mark: mark) + "\""
            let cost = prefix.utf8.count + (image.data.count + 2) / 3 * 4 + suffix.utf8.count
            guard emitted + cost <= budget else {
                out += ns.substring(with: match.range)
                continue
            }
            emitted += cost
            out += ns.substring(with: match.range(at: 1)) + prefix + image.data.base64EncodedString() + suffix
        }
        out += ns.substring(from: cursor)
        return out
    }
}

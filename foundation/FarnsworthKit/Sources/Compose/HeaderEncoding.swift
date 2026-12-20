import Foundation

/// Pure header-value helpers (RFC 2822/2047/2231). Extracted from MIMEBuilder so header
/// encoding lives in one focused, testable place. Internal: exercised via `@testable import`.
enum HeaderEncoding {
    /// Characters that must never reach a raw header line: CR/LF (which would split the header
    /// block and allow header injection) plus the rest of the Unicode control/format range.
    static let unsafeCharacters = CharacterSet.controlCharacters.union(.newlines)

    /// Strips CR, LF, and other control characters from a value bound for a MIME header.
    static func sanitize(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter { !unsafeCharacters.contains($0) }))
    }

    /// Additionally strips `"` and `\`, which would break out of a quoted-string parameter.
    static func quotedStringSafe(_ s: String) -> String {
        String(sanitize(s).unicodeScalars.filter { $0 != "\"" && $0 != "\\" })
    }

    /// RFC 2047 encoded-word(s) for non-ASCII header values; sanitized pass-through for ASCII.
    /// Chunks on UTF-8 scalar boundaries so each `=?UTF-8?B?...?=` word stays within the 75-char
    /// limit (10 prefix + 2 suffix + base64(<=45 bytes)=<=60 => <=72). Scalars are <=4 bytes, so
    /// even a heavily-combined grapheme cluster is split across words without exceeding the limit
    /// (RFC 2047 forbids splitting a codepoint, not a grapheme). Words are space-separated;
    /// `foldHeaderLine` applies the CRLF folding.
    static func encodedWord(_ s: String) -> String {
        let sanitized = sanitize(s)
        if sanitized.allSatisfy({ $0.isASCII }) { return sanitized }
        let maxBytesPerWord = 45
        var words: [String] = []
        var chunk = ""
        var chunkBytes = 0
        for scalar in sanitized.unicodeScalars {
            let n = String(scalar).utf8.count
            if chunkBytes + n > maxBytesPerWord && !chunk.isEmpty {
                words.append("=?UTF-8?B?\(Data(chunk.utf8).base64EncodedString())?=")
                chunk = ""; chunkBytes = 0
            }
            chunk.unicodeScalars.append(scalar); chunkBytes += n
        }
        if !chunk.isEmpty { words.append("=?UTF-8?B?\(Data(chunk.utf8).base64EncodedString())?=") }
        return words.joined(separator: " ")
    }

    /// A Content-Type/Content-Disposition filename parameter. ASCII -> quoted `name="value"`.
    /// Non-ASCII -> RFC 2231 extended `name*=UTF-8''<percent-encoded>` (unquoted), extended-only.
    static func rfc2231Param(_ name: String, _ value: String) -> String {
        let v = sanitize(value)
        if v.allSatisfy({ $0.isASCII }) {
            return "\(name)=\"\(quotedStringSafe(v))\""
        }
        let encoded = v.utf8.map { byte -> String in
            isAttributeChar(byte) ? String(UnicodeScalar(byte)) : String(format: "%%%02X", Int(byte))
        }.joined()
        return "\(name)*=UTF-8''\(encoded)"
    }

    /// RFC 2231 attribute-char: printable US-ASCII except SPACE, CTLs, `*`, `'`, `%`, and tspecials.
    private static func isAttributeChar(_ b: UInt8) -> Bool {
        guard b > 0x20, b < 0x7F else { return false }
        let disallowed = Set("*'%()<>@,;:\\\"/[]?= ".unicodeScalars)
        return !disallowed.contains(UnicodeScalar(b))
    }

    /// Encodes an address list (each element is one recipient), joined with ", ".
    static func encodeAddressList(_ addrs: [String]) -> String {
        addrs.map(encodeAddress).joined(separator: ", ")
    }

    /// `Display Name <addr@host>` -> RFC 2047-encode a non-ASCII display name, keep the
    /// angle-addr verbatim. Bare `addr@host` (or an unparseable value) -> sanitized pass-through.
    /// Exotic forms (groups, quoted names with specials, comments) are punted.
    static func encodeAddress(_ addr: String) -> String {
        let trimmed = sanitize(addr).trimmingCharacters(in: .whitespaces)
        guard let open = trimmed.lastIndex(of: "<"), trimmed.hasSuffix(">") else {
            return sanitize(addr)   // bare addr-spec: pass through
        }
        let name = trimmed[..<open].trimmingCharacters(in: .whitespaces)
        let angle = String(trimmed[open...])            // "<addr@host>"
        if name.isEmpty { return angle }
        if name.allSatisfy({ $0.isASCII }) { return "\(name) \(angle)" }
        // A name quoted for its comma (`AddressParser.format`) is encoded as the name alone (review
        // 3-compose-send #9): encoding the quote marks too made them part of what the recipient sees.
        // An encoded-word already keeps a comma from separating anything.
        return "\(encodedWord(unquoted(name))) \(angle)"
    }

    /// The text of a quoted-string, its escapes undone, or `name` as it is when it is not one.
    private static func unquoted(_ name: String) -> String {
        guard name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") else { return name }
        var out = ""
        var escaped = false
        for ch in name.dropFirst().dropLast() {
            if escaped { out.append(ch); escaped = false }
            else if ch == "\\" { escaped = true }
            else { out.append(ch) }
        }
        return out
    }

    /// Assembles `Name: value` and folds at whitespace so lines target <=78 octets (RFC 5322
    /// recommends <=78). Folding inserts CRLF before an existing space, which becomes the
    /// continuation line's leading folding-whitespace, so unfolding recovers the value exactly
    /// (including whitespace runs). The header name is never left alone on a line.
    ///
    /// Known limitation (deferred): a single token with no interior whitespace that exceeds the
    /// line limit is left unfolded (RFC 5322 folding cannot split it). Such a token longer than
    /// 998 octets would breach the hard limit; realistic addresses / message-ids / filenames are
    /// well under 998. The proper fix for very long parameters is RFC 2231 continuation
    /// (`filename*0*=`…), which is out of scope here.
    static func foldHeaderLine(name: String, value: String) -> String {
        let full = "\(name): \(value)"
        if full.utf8.count <= 78 { return full }
        let prefix = "\(name):"
        var output = ""       // emitted lines, joined by CRLF
        var line = ""         // current line's committed content (through the last space)
        var seg = ""          // current segment since the last space (its leading space + chars)
        for ch in full {
            if ch == " " {
                line += seg    // the space ends the previous segment
                seg = " "      // start a new segment with this space
            } else {
                seg.append(ch)
            }
            // Fold before the current segment's leading space once the line would exceed the
            // target. Never fold when `line` is only the header name (avoid a bare "Name:" line).
            if line.utf8.count + seg.utf8.count > 78 && !line.isEmpty && line != prefix {
                output += (output.isEmpty ? "" : "\r\n") + line
                line = ""      // continuation begins with `seg`, which starts with a space
            }
        }
        line += seg
        output += (output.isEmpty ? "" : "\r\n") + line
        return output
    }
}

import Foundation
import MailStore

/// Best-effort RFC 2047 encoded-word decoder for header display. Handles Q and B
/// encodings and the common charsets (UTF-8, ISO-8859-1). Unknown charset/encoding
/// leaves the token as-is rather than throwing.
enum RFC2047 {
    private static let re = try! NSRegularExpression(
        pattern: "=\\?([^?]+)\\?([BbQq])\\?([^?]*)\\?=")

    static func decode(_ s: String) -> String {
        guard s.contains("=?") else { return s }
        let ns = s as NSString
        let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return s }
        var out = ""
        var cursor = 0
        for (i, m) in matches.enumerated() {
            let between = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            // RFC 2047: whitespace separating two adjacent encoded-words is dropped.
            if !(i > 0 && between.trimmingCharacters(in: .whitespaces).isEmpty) {
                out += between
            }
            let charset = ns.substring(with: m.range(at: 1))
            let enc = ns.substring(with: m.range(at: 2)).uppercased()
            let text = ns.substring(with: m.range(at: 3))
            out += decodeWord(charset: charset, enc: enc, text: text) ?? ns.substring(with: m.range)
            cursor = m.range.location + m.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    private static func decodeWord(charset: String, enc: String, text: String) -> String? {
        let data: Data?
        if enc == "B" {
            data = Data(base64Encoded: text)
        } else {
            var bytes = [UInt8]()
            let chars = Array(text)
            var j = 0
            while j < chars.count {
                let c = chars[j]
                if c == "_" {
                    bytes.append(0x20); j += 1
                } else if c == "=", j + 2 < chars.count, let byte = UInt8(String(chars[j + 1 ... j + 2]), radix: 16) {
                    bytes.append(byte); j += 3
                } else {
                    bytes.append(contentsOf: Array(String(c).utf8)); j += 1
                }
            }
            data = Data(bytes)
        }
        guard let data else { return nil }
        let cs = charset.uppercased()
        let encoding: String.Encoding = cs.contains("UTF-8") ? .utf8
            : (cs.contains("8859-1") || cs.contains("LATIN1")) ? .isoLatin1
            : .utf8
        return String(data: data, encoding: encoding)
    }
}

/// Parses a human display name out of a raw From-header value.
public enum DisplayName {
    public static func from(_ header: String) -> String {
        let decoded = RFC2047.decode(header).trimmingCharacters(in: .whitespaces)
        guard !decoded.isEmpty else { return "" }
        if let lt = decoded.lastIndex(of: "<"), let gt = decoded.lastIndex(of: ">"), lt < gt {
            let namePart = decoded[..<lt].trimmingCharacters(in: .whitespaces)
            let addr = decoded[decoded.index(after: lt) ..< gt].trimmingCharacters(in: .whitespaces)
            let name = unquote(namePart)
            return name.isEmpty ? addr : name
        }
        return unquote(decoded)
    }

    private static func unquote(_ s: String) -> String {
        var t = s
        if t.count >= 2, t.hasPrefix("\""), t.hasSuffix("\"") {
            t = String(t.dropFirst().dropLast())
        }
        return t.trimmingCharacters(in: .whitespaces)
    }
}

extension DisplayName {
    /// Display names for an address-list header (To, Cc, Bcc), in order (GRE-447 spec §8.3).
    ///
    /// Parsed with the foundation `AddressParser`, so `"Doe, John" <j@x.com>` is one person, not two.
    /// Each name is RFC 2047-decoded; an address with no name shows as the address.
    ///
    /// A part with no "@" is dropped (ruling R12). `AddressParser` has no group grammar, so an empty
    /// group such as `undisclosed-recipients:;` comes back as a bare addr-spec and would otherwise be
    /// listed as a recipient. Gmail does not deliver to a local-only address, so nothing real is lost.
    public static func names(inList header: String) -> [String] {
        AddressParser.parse(header).filter { $0.email.contains("@") }.map { address in
            let name = address.name.map { RFC2047.decode($0).trimmingCharacters(in: .whitespaces) } ?? ""
            return name.isEmpty ? address.email : name
        }
    }

    /// Name and address for every entry in an address-list header (GRE-483).
    ///
    /// The pair form of `names(inList:)`, which returns names only and so cannot back a token that
    /// copies or replies to one recipient. Same rules: RFC 2047-decoded names, the address shown when
    /// there is no name, and entries with no "@" dropped (ruling R12).
    public static func people(inList header: String) -> [Person] {
        AddressParser.parse(header).filter { $0.email.contains("@") }.map { address in
            let name = address.name.map { RFC2047.decode($0).trimmingCharacters(in: .whitespaces) } ?? ""
            return Person(name: name.isEmpty ? address.email : name, address: address.email)
        }
    }

    /// The lowercased address in a single-address header such as From, or "" when there is none.
    /// Lowercased because it seeds the avatar colour, which must not change with capitalisation, and
    /// because the GRE-188 trusted-sender list compares against it.
    ///
    /// NEVER display or copy this value: see `addressAsWritten`.
    public static func address(_ header: String) -> String {
        AddressParser.parse(header).first?.email.lowercased() ?? ""
    }

    /// The same address with its case intact, for showing to the user and for copying (GRE-480).
    ///
    /// Separate from `address` deliberately. That one normalises so an avatar colour and a trust
    /// comparison stay stable, which is exactly wrong for display: the local part of an address is
    /// case-sensitive per RFC 5321, so handing back a lowercased copy of `Ada.Lovelace@Example.COM`
    /// would show and paste an address the sender does not use.
    /// A part with no "@" is dropped, matching `names(inList:)` (ruling R12): `AddressParser` is
    /// tolerant and hands back a bare word as an addr-spec, so a `From: Just A Name` with no angle
    /// brackets would otherwise be shown and copied as if it were an address. `address` above does NOT
    /// filter, deliberately: a junk value there only picks an avatar colour, and changing it would move
    /// colours and trusted-sender comparisons for no reported defect.
    public static func addressAsWritten(_ header: String) -> String {
        AddressParser.parse(header).first { $0.email.contains("@") }?.email ?? ""
    }
}

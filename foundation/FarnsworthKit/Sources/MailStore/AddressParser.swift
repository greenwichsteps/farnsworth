import Foundation

/// One parsed email address: an optional (unquoted) display name + the addr-spec.
public struct EmailAddress: Sendable, Equatable {
    public let name: String?
    public let email: String
    public init(name: String?, email: String) { self.name = name; self.email = email }
}

/// A tolerant RFC 5322 address-list parser. Splits on commas that are NOT inside a quoted
/// display name or angle brackets, so `"Doe, John" <j@x.com>` is ONE address, not two — which the
/// old naive `String.split(separator: ",")` got wrong. It does not aim for full grammar coverage
/// (no group syntax, comments only stripped incidentally); it aims to split an address list
/// correctly and pull out `{name, email}` for the common real-world header shapes.
///
/// Lives in `MailStore`, not `Compose`, since GRE-447: the conversation view parses stored To / Cc /
/// Bcc headers, and `FarnsworthUI` may import only `MailStore`. It parses header strings the store
/// already holds, so this is its natural home; `Compose` never used it itself.
public enum AddressParser {
    /// Parse an address-list header value into addresses. Empty / whitespace-only parts are dropped,
    /// as are parts with no usable addr-spec.
    public static func parse(_ list: String) -> [EmailAddress] {
        splitTopLevel(list).compactMap { address(from: $0) }
    }

    /// Just the addr-specs (drops display names). Matches the old `Composer.addresses(in:)` contract.
    public static func emails(_ list: String) -> [String] { parse(list).map(\.email) }

    /// Each address of a typed list, canonically formatted on its own (GRE-512 Task 5). The one
    /// place a compose field becomes the recipient list that goes out: `LiveOutbox.enqueue` and
    /// `ComposeModel`'s pre-send write of an autosaved draft both use it, so a message sent through
    /// either path carries the same To/Cc/Bcc. A naive comma split would turn `"Doe, John" <j@x.com>`
    /// into two recipients.
    public static func recipients(_ list: String) -> [String] { parse(list).map { format([$0]) } }

    /// Canonical rendering: `Name <email>` (name quoted when it contains specials) or bare `email`.
    public static func format(_ addresses: [EmailAddress]) -> String {
        addresses.map { a in
            guard let name = a.name, !name.isEmpty else { return a.email }
            return "\(quoteIfNeeded(name)) <\(a.email)>"
        }.joined(separator: ", ")
    }

    // MARK: - Splitting

    /// Split on top-level commas — those not inside a "quoted string" or <angle brackets>.
    private static func splitTopLevel(_ s: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var angle = 0
        var escaped = false
        for ch in s {
            if escaped { current.append(ch); escaped = false; continue }
            switch ch {
            case "\\" where inQuotes:
                current.append(ch); escaped = true
            case "\"":
                inQuotes.toggle(); current.append(ch)
            case "<" where !inQuotes:
                angle += 1; current.append(ch)
            case ">" where !inQuotes:
                if angle > 0 { angle -= 1 }; current.append(ch)
            case "," where !inQuotes && angle == 0:
                parts.append(current); current = ""
            default:
                current.append(ch)
            }
        }
        parts.append(current)
        return parts
    }

    // MARK: - One address

    private static func address(from raw: String) -> EmailAddress? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        // `Display Name <addr>` — the addr-spec's angle brackets are those OUTSIDE any quoted display
        // name (a quoted name may itself contain `<`/`>`, e.g. `"Bob <VIP>" <bob@x.com>`).
        if let (lt, gt) = angleRange(in: s) {
            let email = String(s[s.index(after: lt)..<gt]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !email.isEmpty else { return nil }
            let namePart = String(s[s.startIndex..<lt]).trimmingCharacters(in: .whitespacesAndNewlines)
            return EmailAddress(name: namePart.isEmpty ? nil : unquote(namePart), email: email)
        }
        // No angle brackets: the whole token is the addr-spec.
        return EmailAddress(name: nil, email: s)
    }

    /// The first top-level `<` and its following top-level `>` (both outside a quoted string), or nil.
    private static func angleRange(in s: String) -> (String.Index, String.Index)? {
        var inQuotes = false
        var escaped = false
        var lt: String.Index?
        var i = s.startIndex
        while i < s.endIndex {
            let ch = s[i]
            if escaped { escaped = false }
            else if ch == "\\" && inQuotes { escaped = true }
            else if ch == "\"" { inQuotes.toggle() }
            else if !inQuotes && ch == "<" && lt == nil { lt = i }
            else if !inQuotes && ch == ">", let l = lt { return (l, i) }
            i = s.index(after: i)
        }
        return nil
    }

    /// Strip a surrounding quoted-string and unescape `\"`/`\\` inside it.
    private static func unquote(_ s: String) -> String {
        guard s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") else { return s }
        let inner = s.dropFirst().dropLast()
        var out = ""
        var escaped = false
        for ch in inner {
            if escaped { out.append(ch); escaped = false }
            else if ch == "\\" { escaped = true }
            else { out.append(ch) }
        }
        return out
    }

    /// Quote a display name for output if it contains RFC specials that require a quoted-string.
    private static func quoteIfNeeded(_ name: String) -> String {
        let specials: Set<Character> = [",", ";", ":", "<", ">", "@", "\"", "\\", "(", ")", "[", "]"]
        guard name.contains(where: { specials.contains($0) }) else { return name }
        let escaped = name.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

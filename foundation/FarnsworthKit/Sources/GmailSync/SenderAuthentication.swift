import Foundation
import GmailAPI
import MailStore

/// Whether Gmail confirmed that a message really comes from its From address's domain (security review
/// L2). "Always load images from <sender>" is keyed on the From address, which anyone can write, so the
/// reading pane honors that trust only when this says yes.
///
/// Gmail writes its verdict as an `Authentication-Results` header (RFC 8601) whose first item is
/// `mx.google.com`, ABOVE every header the message arrived with. A sender can include a header of its
/// own claiming the same `mx.google.com` and `dmarc=pass`, but it can only sit below Gmail's, so only the
/// FIRST `mx.google.com` header counts.
///
/// Confirmed means `dmarc=pass` for the From domain we read (its `header.from`), or, for a domain that
/// publishes no DMARC record, a passing DKIM signature or SPF check whose domain is the From domain or a
/// parent or child of it, compared by whole labels. That is narrower than DMARC's own relaxed alignment
/// (sibling subdomains do not match), which only ever errs toward not loading.
public enum SenderAuthentication {
    /// Nil for a response with no headers at all ("not captured", as `UnsubscribeHeaders` treats it);
    /// otherwise whether Gmail's verdict confirms the From domain. No verdict at all is `false`.
    public static func confirmed(headers: [GmailMessageMeta.Header]) -> Bool? {
        guard !headers.isEmpty else { return nil }
        let from = headers.first { $0.name.lowercased() == "from" }?.value ?? ""
        // Exactly one address: the reading pane trusts `AddressParser.parse(from).first`, and a line with
        // more than one has no single sender for Gmail's verdict to be about.
        let addresses = AddressParser.emails(from)
        guard addresses.count == 1, let fromDomain = addresses.first.flatMap(domain(of:)), !fromDomain.isEmpty,
              let gmail = headers.lazy
                .filter({ $0.name.lowercased() == "authentication-results" })
                .map({ statements($0.value) })
                .first(where: { $0.first.map(authservID) == "mx.google.com" })
        else { return false }

        for statement in gmail.dropFirst() {
            let tokens = statement.split(whereSeparator: \.isWhitespace).map { String($0).lowercased() }
            guard let head = tokens.first, let eq = head.firstIndex(of: "=") else { continue }
            let method = head[..<eq], result = head[head.index(after: eq)...]
            guard result == "pass" else { continue }
            let props = Dictionary(tokens.dropFirst().compactMap { t -> (String, String)? in
                guard let i = t.firstIndex(of: "=") else { return nil }
                return (String(t[..<i]), String(t[t.index(after: i)...]))
            }, uniquingKeysWith: { first, _ in first })
            // DMARC checked the domain GMAIL read from the From line. It counts only when that is the
            // domain we read too (`header.from`), so a From line the two parsers read differently can
            // never lend one domain's pass to another (automated review of 5ab391f0).
            if method == "dmarc" {
                if let checked = props["header.from"].flatMap(domain(of:)), checked == fromDomain { return true }
                continue
            }
            let signer: String? = switch method {
            case "dkim": props["header.d"] ?? props["header.i"]
            case "spf": props["smtp.mailfrom"]
            default: nil
            }
            if let signer, let d = domain(of: signer), aligned(d, fromDomain) { return true }
        }
        return false
    }

    /// The domain after the last `@`, or the whole value when there is none (`header.d=example.com`).
    /// Lowercased, quotes and a trailing dot removed.
    private static func domain(of value: String) -> String? {
        var d = value.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? value
        d = d.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\"<> ."))
        return d.isEmpty ? nil : d
    }

    /// Equal, or one is a subdomain of the other at a label boundary.
    private static func aligned(_ a: String, _ b: String) -> Bool {
        a == b || a.hasSuffix("." + b) || b.hasSuffix("." + a)
    }

    /// The authserv-id: the first word of the first statement (a version number may follow it).
    private static func authservID(_ statement: String) -> String {
        statement.split(whereSeparator: \.isWhitespace).first.map { String($0).lowercased() } ?? ""
    }

    /// The header split at top-level `;`, with `(comments)` removed and `"quoted strings"` kept whole,
    /// so text a sender controls inside either can never read as a result of its own.
    private static func statements(_ value: String) -> [String] {
        var out: [String] = [], current = "", depth = 0, quoted = false, escaped = false
        for c in value {
            if escaped { if depth == 0 { current.append(c) }; escaped = false; continue }
            if c == "\\" && (quoted || depth > 0) { escaped = true; if depth == 0 { current.append(c) }; continue }
            if quoted { current.append(c); if c == "\"" { quoted = false }; continue }
            switch c {
            case "(": depth += 1
            case ")": depth = max(0, depth - 1)
            case _ where depth > 0: continue
            case "\"": quoted = true; current.append(c)
            case ";": out.append(current); current = ""
            default: current.append(c)
            }
        }
        out.append(current)
        return out.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}

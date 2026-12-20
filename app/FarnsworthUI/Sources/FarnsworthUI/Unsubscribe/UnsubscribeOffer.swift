import Foundation

/// The unsubscribe email a sender's `mailto:` asks for (GRE-574): one address, a subject and a body.
public struct UnsubscribeEmail: Sendable, Equatable {
    public let to: String
    public let subject: String
    public let body: String
    public init(to: String, subject: String, body: String) { self.to = to; self.subject = subject; self.body = body }
}

/// What a message's List-Unsubscribe (RFC 2369) and List-Unsubscribe-Post (RFC 8058) headers offer
/// (GRE-574, app/gre-574-unsubscribe-design.md). Parsed from the stored headers when the pane builds a
/// message; nil when nothing usable is offered.
///
/// Only `https:` and `mailto:` are ever used. Plain `http:`, `javascript:`, `data:` and every other
/// scheme are ignored, as is an https URI with user info (`https://bank.example@evil.example`) or no
/// host. The first URI of each scheme counts.
public struct UnsubscribeOffer: Sendable, Equatable {
    public enum Method: Sendable, Equatable {
        case oneClick(URL)
        case email(UnsubscribeEmail)
        case web(URL)
    }

    /// The https URI, when the sender also says it takes RFC 8058's one-click POST.
    public let oneClick: URL?
    public let email: UnsubscribeEmail?
    /// The https URI, to open in the browser. The same address as `oneClick` when there is one.
    public let web: URL?

    /// The founder's order (2026-11-06): one-click if supported, else the email, else the web page.
    /// Stored, and set by the one initialiser, which refuses an offer with no method at all, so there is
    /// no state in which this has nothing to say (review M6).
    public let best: Method

    private init?(oneClick: URL?, email: UnsubscribeEmail?, web: URL?) {
        if let oneClick { best = .oneClick(oneClick) }
        else if let email { best = .email(email) }
        else if let web { best = .web(web) }
        else { return nil }
        self.oneClick = oneClick; self.email = email; self.web = web
    }

    /// What a failed `method` may offer next, as a button in its failure alert (never silently: each
    /// method is a different outward action). An email has none: it is queued, and the Outbox owns a
    /// failure to send it. A web page has none: it opened, or the browser said why not.
    public func fallback(after method: Method) -> Method? {
        guard case .oneClick = method else { return nil }
        if let email { return .email(email) }
        if let web { return .web(web) }
        return nil
    }

    /// Longest URI considered, and the most of the header read: a real header is a few hundred bytes.
    static let maxURILength = 2_048
    static let maxHeaderLength = 8_192
    static let maxSubjectLength = 200
    /// Review M3: an unsubscribe email needs a word or a token, not a letter; the cap keeps a hostile
    /// header from sending a page of text in the user's name that the confirmation does not show.
    static let maxBodyLength = 200
    /// What a list manager such as Mailman parses when the mailto names no subject or body.
    static let defaultText = "unsubscribe"

    public static func parse(listUnsubscribe: String?, post: String?) -> UnsubscribeOffer? {
        guard let header = listUnsubscribe?.prefix(maxHeaderLength), !header.isEmpty else { return nil }
        var https: URL?
        var email: UnsubscribeEmail?
        for candidate in bracketed(String(header)) where candidate.count <= maxURILength {
            guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased() else { continue }
            switch scheme {
            case "https" where https == nil: https = safeHTTPS(url)
            case "mailto" where email == nil: email = unsubscribeEmail(url)
            default: continue
            }
        }
        let isOneClick = post?.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("List-Unsubscribe=One-Click") == .orderedSame
        return UnsubscribeOffer(oneClick: isOneClick ? https : nil, email: email, web: https)
    }

    /// Every `<...>` in the header, with all whitespace inside removed (RFC 2369: whitespace inside the
    /// brackets is to be ignored, which is also how a folded long URI unfolds). Text outside brackets
    /// (commas, comments, a bare URI) is ignored.
    static func bracketed(_ header: String) -> [String] {
        var out: [String] = []
        var current: String?
        for ch in header {
            if ch == "<" { current = "" }
            else if ch == ">" {
                if let c = current, !c.isEmpty { out.append(c) }
                current = nil
            } else if !ch.isWhitespace, !ch.isNewline { current?.append(ch) }
        }
        return out
    }

    /// The URL with its scheme lowercased, or nil for user info or no host.
    private static func safeHTTPS(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              // No port (security review L2, 2026-11-11): the alert names the host only, and a port is how
              // a header aims at a service other than a list's web server. Sign-in links refuse one too.
              parts.port == nil,
              // Final review: a host that is not a valid DNS name is refused, not displayed. Checked on
              // the URL as the header wrote it (a "%" or a hidden scalar there refuses it outright)...
              let written = ShownHost.of(url) else { return nil }
        parts.scheme = "https"
        // ...and on the URL that will be requested, which must name the SAME host: what is shown and
        // where the request goes are one string, never a cleaned copy of it.
        guard let result = parts.url, ShownHost.of(result) == written else { return nil }
        return result
    }

    /// A bare addr-spec (review M2): exactly one "@", something on each side, and none of the characters
    /// that make a display name, a group, a quoted local part or a route. `MailtoLink` has already
    /// percent-decoded it, so an encoded `<` or `,` is caught here too.
    static func isPlainAddress(_ s: String) -> Bool {
        let parts = s.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        let forbidden = CharacterSet(charactersIn: "<>;,\"()[]\\:").union(.whitespacesAndNewlines).union(.controlCharacters)
        return s.rangeOfCharacter(from: forbidden) == nil
    }

    /// The sender-chosen subject with every control (Cc) and format (Cf) scalar removed, bidi overrides
    /// and isolates (U+202A-202E, U+2066-2069) and marks (U+200E/F) included, and typographic quotes too,
    /// so it can neither reorder nor imitate the confirmation's own text (re-review, security hook).
    static func shownSafely(_ s: String) -> String {
        let quotes: Set<UInt32> = [0x201C, 0x201D, 0x2018, 0x2019]
        let kept = s.unicodeScalars.filter { !isHidden($0) && !quotes.contains($0.value) }
        return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
    }

    /// Control (Cc), format (Cf, bidi overrides and isolates and marks included) and line or paragraph
    /// separator (Zl, Zp) scalars: invisible or layout-changing, never shown from a sender's text.
    static func isHidden(_ u: Unicode.Scalar) -> Bool {
        switch u.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// The first address only; Cc, Bcc and any further address are ignored, so a hostile header cannot
    /// turn one click into mail to third parties. Subject is one line (`MailtoLink` flattens it).
    private static func unsubscribeEmail(_ url: URL) -> UnsubscribeEmail? {
        guard let link = MailtoLink(url) else { return nil }
        let first = link.to.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard isPlainAddress(first) else { return nil }
        let cleaned = shownSafely(link.seed.subject)
        let subject = cleaned.isEmpty ? defaultText : String(cleaned.prefix(maxSubjectLength))
        // The body as the confirmation shows it and as it is sent, one and the same (GRE-590): no hidden
        // characters, one line, at most 200 characters. A list command fits on one line.
        let oneLine = link.seed.body.components(separatedBy: .whitespacesAndNewlines).joined(separator: " ")
        let shownBody = shownSafely(oneLine).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let body = shownBody.isEmpty ? defaultText : String(shownBody.prefix(maxBodyLength))
        return UnsubscribeEmail(to: first, subject: subject, body: body)
    }
}

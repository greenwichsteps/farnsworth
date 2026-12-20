import Foundation

/// The host an Unsubscribe alert SHOWS, which is exactly the host the request goes to, and the test of
/// whether an https method may be offered at all (GRE-574 reviews, security hook).
///
/// Display and destination are ONE string: the host as written in the URL's own absolute string (what
/// the request is built from), lowercased. Nothing is stripped, decoded or re-encoded here (a cleaned string that is
/// shown while the raw one is requested is a parser differential). It must be a plain DNS name: every
/// label `^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`, at least one dot, at most 253 characters. So:
///
/// - a raw Unicode host is put in IDNA form by Foundation when the URL is parsed (`аpple.com` becomes
///   `xn--pple-43d.com` in the absolute string), and that is what is shown and requested;
/// - Foundation's IDNA mapping DROPS raw U+200B, U+00AD and U+FEFF from a host, and refuses a raw
///   U+202E, U+2028 or a control character outright (probed 2026-11-06), so those never reach here;
/// - any PERCENT-ENCODED host (a hidden scalar, a space, a Unicode label smuggled as `%C3%BC`) keeps its
///   "%" in the absolute string and is refused, since what Foundation would request there is not a name
///   anyone can be shown.
///
/// The one owner of these rules: the Unsubscribe alert and the sign-in link bar (GRE-571, through
/// `LoginCode.dnsHost` and `LoginCode.dnsName(domain:)`) both ask here. Where the two branches' rules
/// differed, the stricter is kept: a trailing dot, user info and a backslash in the authority are
/// refused (sign-in links had accepted them), and a host Foundation decodes to a hidden scalar or
/// writes with a "%" is refused too (sign-in links' own checks, kept as a second layer).
enum ShownHost {
    static func of(_ url: URL) -> String? {
        guard let shown = literalHost(url.absoluteString).flatMap(of(host:)) else { return nil }
        // GRE-571's checks on what Foundation itself reads, so no reading of the URL disagrees with the
        // literal one: the decoded host (and the escaped host, decoded) holds no hidden scalar, and the
        // components' encoded host holds no "%".
        guard let decoded = url.host, let escaped = url.host(percentEncoded: true),
              let encoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.encodedHost,
              !encoded.contains("%") else { return nil }
        for raw in [decoded, escaped.removingPercentEncoding ?? "%"]
        where raw.unicodeScalars.contains(where: isHiddenInHost) { return nil }
        return shown
    }

    /// A bare domain (a sender's, after the "@") under the same rules, as the host of an https URL: an
    /// international name in its xn-- form, everything else as `of(_:)` says. Anything that would end the
    /// host early ("/", "?", "#", "@", ":", "\\", "%", whitespace) is refused rather than cut off.
    static func of(domain: String) -> String? {
        guard !domain.isEmpty,
              !domain.unicodeScalars.contains(where: { "/?#@:\\%".unicodeScalars.contains($0)
                                                      || $0.properties.isWhitespace }),
              let url = URL(string: "https://" + domain + "/") else { return nil }
        return of(url)
    }

    private static func isHiddenInHost(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    /// The host exactly as written in the absolute string: after "//", up to the first "/", "?" or "#",
    /// without a ":port". Read from the text itself because Foundation's own accessors disagree with it
    /// (probed 2026-11-06: for `аpple.com` the absolute string says `xn--pple-43d.com` while
    /// `URLComponents(string:)` and `host(percentEncoded:)` say `%D0%B0pple.com`). User info is refused
    /// by the parser before this, so an "@" here fails the LDH check.
    static func literalHost(_ absolute: String) -> String? {
        guard let start = absolute.range(of: "//") else { return nil }
        let rest = absolute[start.upperBound...]
        let authority = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        let host = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)
        return (host?.isEmpty ?? true) ? nil : host
    }

    /// A host string accepted only if it is already a plain DNS name; returned lowercased.
    static func of(host: String) -> String? {
        guard host.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        let lower = host.lowercased()
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, lower.count <= 253, labels.allSatisfy({ isLDH(String($0)) }) else { return nil }
        // Not a numeric address in any of the legacy forms the resolver accepts (1.2.3.4, 127.1, 0x7f.1,
        // 0177.0.0.1): those reach loopback or the LAN under a name nobody recognises. A real top-level
        // domain is never all digits and never starts with "0x".
        let last = String(labels.last!)
        guard !last.allSatisfy(\.isNumber), !last.hasPrefix("0x") else { return nil }
        // Nor a name that only means something on the user's own network (a printer, a router): a
        // confirmed POST must not reach it under a name that looks ordinary (security review, 2026-12-08).
        guard !Self.homeNetworkSuffixes.contains(where: { lower.hasSuffix($0) }) else { return nil }
        return lower
    }

    /// Special-use and common home-network suffixes (RFC 6761, 6762, 8375 and ICANN's `.internal`).
    static let homeNetworkSuffixes = [".local", ".lan", ".home.arpa", ".internal", ".localhost"]

    /// `^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`
    static func isLDH(_ label: String) -> Bool {
        let s = Array(label.utf8)
        guard (1...63).contains(s.count) else { return false }
        func alnum(_ c: UInt8) -> Bool { (97...122).contains(c) || (48...57).contains(c) }
        guard alnum(s.first!), alnum(s.last!) else { return false }
        return s.allSatisfy { alnum($0) || $0 == 45 }
    }
}

import Foundation

/// Lives in MailStore, the one module every layer imports, so the sync fan-out (GmailSync) can summarise
/// the ERROR itself where it is caught, before it becomes prose (GRE-580 re-review).
///
/// The `.public` half of a failure log line: never prose, only codes (GRE-580 review I1). An error's text
/// (Gmail's message, a localized description) can quote an address or a URL, so call sites log THIS as
/// `.public` and the full text `.private`, the `ComposeModel.logWriteFailure` pattern.
public enum LogSummary {
    /// Error types whose bare name (`String(describing:)` of a case with no payload, or a type name) may
    /// be logged as it is. From the codebase's own error types plus the system ones it meets.
    public static let knownBareNames: Set<String> = [
        "CancellationError", "DecodingError", "EncodingError", "URLError", "GmailError", "CalendarError",
        "PeopleError", "FetchError", "PagingError", "AccountError", "OAuthError", "MutationQueueError",
        "SignInExpired", "TokenEndpointError",
    ]
    /// The app's own error CASE names (`GmailError`, `PagingError`, `OAuthError`, `AccountError`, sync's),
    /// which `String(describing:)` renders bare ("pagingStalled") or with a payload ("http(status: ...)").
    public static let knownCaseNames: Set<String> = [
        "historyTooOld", "pagingStalled", "syncTokenExpired", "http", "noPort", "noCode", "stateMismatch",
        "notAuthenticated", "accessDenied", "canceled", "timedOut", "accountRemoved", "timeout", "rateLimited",
    ]

    /// "HTTP 400 failedPrecondition" from a `GmailError.http` description or a localized "(HTTP 400)";
    /// "NSURLErrorDomain -1009" from an NSError description; "GmailAPI.GmailError error 1" from Foundation's
    /// generic text; a leading Swift type or case rendering (`GmailError.http(...)`), at most 40 characters;
    /// a known bare error type name; otherwise "error".
    public static func failure(_ error: any Error) -> String { failure(String(describing: error)) }

    public static func failure(_ text: String) -> String {
        // `String(describing: Optional(e))` wraps the rendering; judge what is inside.
        var described = text
        while described.hasPrefix("Optional("), described.hasSuffix(")") {
            described = String(described.dropFirst("Optional(".count).dropLast())
        }
        if described == "nil" { return "no error" }
        func match(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: described, range: NSRange(described.startIndex..., in: described))
            else { return nil }
            return (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: described).map { String(described[$0]) } }
        }
        if let status = match(#"(?:status: |HTTP )([0-9]{3})"#)?.first {
            let reason = match(#"\\?"reason\\?": *\\?"([A-Za-z]+)"#)?.first
            return "HTTP \(status)" + (reason.map { " \($0)" } ?? "")
        }
        if let parts = match(#"Domain=([A-Za-z0-9_.]+) Code=(-?[0-9]+)"#), parts.count == 2 {
            return "\(parts[0]) \(parts[1])"
        }
        if let parts = match(#"\(([A-Za-z0-9_.]+) error (-?[0-9]+)\.\)"#), parts.count == 2 {
            return "\(parts[0]) error \(parts[1])"
        }
        // A Swift type or case rendering only (security review): an identifier path whose FIRST segment
        // starts upper case, immediately followed by "(" ("GmailError.http(", "URLError("). No end-of-string
        // branch, so a bare dotted path ("mail.example.com") never qualifies, and a last segment shaped
        // like a top-level domain ("Mail.Example.com(") is refused too. A bare name with nothing after
        // it is kept only if it is one of the error types the app logs.
        if let ident = match(#"\A([A-Z][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)\("#)?.first,
           ident.range(of: #"\.[a-z]{2,3}\z"#, options: .regularExpression) == nil {
            return String(ident.prefix(40))
        }
        if knownBareNames.contains(described) { return described }
        // One of the app's own case names, bare or followed by its payload.
        if let name = match(#"\A([a-z][A-Za-z0-9_]*)(?:\(|\z)"#)?.first, knownCaseNames.contains(name) { return name }
        // The same, qualified by its type, as an Optional's payload renders it ("GmailAPI.GmailError.pagingStalled").
        if let name = match(#"\A(?:[A-Z][A-Za-z0-9_]*\.)+([a-z][A-Za-z0-9_]*)(?:\(|\z)"#)?.first,
           knownCaseNames.contains(name) { return name }
        return "error"
    }
}

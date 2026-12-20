import Foundation
import os

/// One line per Gmail request (GRE-584): which endpoint, the status, how long it took, and which try it
/// was. Added to find what bursts past Gmail's per-user rate limit after a launch, which nothing logged
/// (live, Mac mini, 2026-11-09): the sync log said only "delta failed: 403 rateLimitExceeded".
///
/// **Never content.** The path keeps its fixed words and replaces every id with `{id}`; the query keeps
/// its parameter NAMES only, since a value can be a search the user typed (`q=`). A rate-limit refusal
/// also logs Google's reason code and its "Retry after" time, both Google's own words about the quota,
/// never the request; the rest of the error body stays out (it can quote what was sent).
///
/// Read with `/usr/bin/log show --style compact --predicate 'subsystem == "com.greenwichsteps.farnsworth"
/// AND category == "gmail-requests"'`.
public enum GmailRequestLog {
    static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "gmail-requests")

    /// `GET /messages/{id}?format`, from the request's URL: fixed words kept, ids and values dropped.
    public static func template(method: String, url: URL) -> String {
        var path = url.path
        if let range = path.range(of: "/users/me") { path = String(path[range.upperBound...]) }
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map { segment -> String in
            let s = String(segment)
            return isFixedWord(s) ? s : "{id}"
        }
        var out = "\(method) /" + segments.joined(separator: "/")
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, !items.isEmpty {
            let names = items.map(\.name).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            out += "?" + names.joined(separator: "&")
        }
        return out
    }

    /// A path word Gmail's API spells the same for everyone ("messages", "settings", "batch", "gmail",
    /// "v1"), as opposed to an id. Lowercase letters only, at most 16 of them, or "v" and digits.
    static func isFixedWord(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 16 else { return false }
        if s.first == "v", s.dropFirst().allSatisfy(\.isNumber), s.count > 1 { return true }
        return s.allSatisfy { $0.isLowercase && $0.isASCII && $0.isLetter }
    }

    /// Google's reason code for a refusal ("rateLimitExceeded", "userRateLimitExceeded"), or nil.
    public static func reason(in body: String) -> String? {
        struct Envelope: Decodable {
            struct Err: Decodable { struct Item: Decodable { let reason: String? }; let errors: [Item]? }
            let error: Err?
        }
        guard let data = body.data(using: .utf8),
              let reason = try? JSONDecoder().decode(Envelope.self, from: data).error?.errors?.first?.reason,
              reason.count <= 40, reason.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return reason
    }

    /// The time in Google's "User-rate limit exceeded. Retry after 2026-11-10T05:12:34.567Z", or nil.
    public static func retryAfter(in body: String) -> Date? {
        guard let range = body.range(of: "Retry after ") else { return nil }
        let rest = body[range.upperBound...]
        let stamp = String(rest.prefix { !$0.isWhitespace && $0 != "\"" && $0 != "," })
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFraction.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
    }

    static func record(method: String, url: URL, status: Int, started: Date, attempt: Int, body: String?) {
        let line = template(method: method, url: url)
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        if status == 403 || status == 429, let body {
            let why = reason(in: body) ?? "unknown"
            let after = retryAfter(in: body).map { ISO8601DateFormatter().string(from: $0) } ?? "none"
            log.notice("\(line, privacy: .public) -> \(status) in \(ms) ms, try \(attempt + 1), reason \(why, privacy: .public), retry after \(after, privacy: .public)")
        } else {
            log.notice("\(line, privacy: .public) -> \(status) in \(ms) ms, try \(attempt + 1)")
        }
    }
}

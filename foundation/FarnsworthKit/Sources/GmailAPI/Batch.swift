import Foundation

public enum GmailBatch {
    /// Prefix of every sub-request's Content-ID. Google echoes a request part's Content-ID on its
    /// response part as `response-<request id>` (the documented batch contract), and that echo is the
    /// ONLY thing tying a 404 to a message: the error body says "Requested entity was not found." and
    /// never names the id.
    static let contentIDPrefix = "msg-"

    /// multipart/mixed body of GET messages.get(metadata) sub-requests.
    public static func requestBody(messageIDs: [String], boundary: String) -> Data {
        var s = ""
        for id in messageIDs {
            s += "--\(boundary)\r\n"
            s += "Content-Type: application/http\r\n"
            s += "Content-ID: <\(contentIDPrefix)\(id)>\r\n\r\n"
            s += "GET /gmail/v1/users/me/messages/\(id)?format=metadata\r\n\r\n"
        }
        s += "--\(boundary)--\r\n"
        return Data(s.utf8)
    }

    /// One batch response, classified. A part that is neither a decodable message nor an attributable
    /// 404 (a 429, a 5xx, a 403 rate limit, anything unparseable) appears in NEITHER list, which is
    /// what makes the caller retry it exactly as before.
    public struct MetadataParse: Sendable {
        public var messages: [GmailMessageMeta]
        public var goneIDs: [String]
        public init(messages: [GmailMessageMeta], goneIDs: [String]) {
            self.messages = messages; self.goneIDs = goneIDs
        }
    }

    /// Messages come from the same boundary-independent JSON scan as always (`parseMetadata`); a
    /// decoded message carries its own id, so it needs no Content-ID. GONE needs one: each part's
    /// inner status line is paired with the Content-ID the same part carried, and only a 404 whose
    /// Content-ID is one of ours (`response-msg-<id>`) is reported. A 404 that cannot be attributed
    /// is left to the retry, because deleting on a guess is the one wrong answer here.
    ///
    /// Line-based and anchored at column 0: Gmail's JSON bodies are indented, and a header value or
    /// snippet that happens to spell `HTTP/1.1 404` or `Content-ID:` sits inside a quoted string on an
    /// indented line, so it cannot be mistaken for a part header or status line.
    public static func parseMetadataResponse(_ data: Data) -> MetadataParse {
        let messages = parseMetadata(data)
        guard let text = String(data: data, encoding: .utf8) else { return MetadataParse(messages: messages, goneIDs: []) }
        var gone: [String] = []
        var partID: String?
        // `isNewline`, not a split on "\n": in Swift "\r\n" is ONE Character, so a CRLF body split on
        // "\n" never splits at all.
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.hasPrefix("--") {
                partID = nil   // a boundary: whatever the previous part said is over
            } else if line.lowercased().hasPrefix("content-id:") {
                partID = ourMessageID(inContentID: line.dropFirst("content-id:".count))
            } else if let status = statusCode(line) {
                if status == 404, let id = partID { gone.append(id) }
                partID = nil   // one status per part; never let it reach the next
            }
        }
        return MetadataParse(messages: messages, goneIDs: gone)
    }

    /// `<response-msg-ID>` -> `ID`; anything else -> nil.
    private static func ourMessageID(inContentID value: Substring) -> String? {
        var v = value.trimmingCharacters(in: .whitespaces)
        if v.hasPrefix("<") && v.hasSuffix(">") { v = String(v.dropFirst().dropLast()) }
        let prefix = "response-" + contentIDPrefix
        guard v.hasPrefix(prefix) else { return nil }
        let id = String(v.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }

    /// `HTTP/1.1 404 Not Found` -> 404. Column 0 only.
    private static func statusCode(_ line: Substring) -> Int? {
        guard line.hasPrefix("HTTP/") else { return nil }
        let fields = line.split(separator: " ", maxSplits: 2)
        guard fields.count >= 2, fields[1].count == 3 else { return nil }
        return Int(fields[1])
    }

    /// The round loop behind `LiveGmailAPI.messagesMetadata`, pulled out so it is testable without a
    /// network (`LiveGmailAPI` talks to `URLSession.shared` directly and has no injectable transport).
    ///
    /// Chunks of `requestSize`, up to `maxRounds` rounds, `sleep(attempt)` BETWEEN rounds that leave anything to
    /// retry, never after the last one: a sleep there buys nothing and, at the live default, held
    /// `syncNow`'s single-flight guard for another 16 s. A GONE id leaves the loop after the round that
    /// reported it: never re-requested, never slept for, never in `missingIDs`. Only ids we asked for
    /// can be reported gone (the final filter), whatever a response part claims. Duplicate ids are
    /// collapsed first, since each becomes a Content-ID and those must be unique within one batch.
    /// `pause` runs between any two consecutive batch requests, never before the first (GRE-584): each
    /// request is up to 10 x 5 = 50 quota units, and sent back to back they burst past Gmail's ~250
    /// units per second per user, so the overflow (and anything else the user's account asked for in
    /// that second, the new-mail check included) was refused with 403 rateLimitExceeded.
    /// Messages per batch request (GRE-584). Each is a sub-request Gmail runs at the same time, and
    /// Gmail limits a user's CONCURRENT requests: with 40 in flight the account was busy about half the
    /// time, and the new-mail check (`history`) was refused 16 times in 27 while every batch itself
    /// succeeded (live request log, Mac mini, 2026-11-09). Ten keep each burst small.
    public static let requestSize = 10

    public static func collectMetadata(ids: [String], maxRounds: Int = 8,
                                       fetch: ([String]) async throws -> MetadataParse,
                                       sleep: (Int) async throws -> Void,
                                       pause: (() async throws -> Void)? = nil) async throws -> MetadataBatch {
        var seen = Set<String>()
        let ids = ids.filter { seen.insert($0).inserted }
        var byID: [String: GmailMessageMeta] = [:]
        var gone = Set<String>()
        var remaining = ids
        var attempt = 0
        var sentOne = false
        while !remaining.isEmpty && attempt < maxRounds {
            for chunk in remaining.chunked(into: requestSize) {
                if sentOne, let pause { try await pause() }
                sentOne = true
                let parsed = try await fetch(chunk)
                for m in parsed.messages { byID[m.id] = m }
                gone.formUnion(parsed.goneIDs)
            }
            remaining = ids.filter { byID[$0] == nil && !gone.contains($0) }
            attempt += 1
            if !remaining.isEmpty && attempt < maxRounds {
                try await sleep(attempt - 1)
            }
        }
        return MetadataBatch(messages: Array(byID.values), missingIDs: remaining,
                             goneIDs: ids.filter { gone.contains($0) && byID[$0] == nil })
    }

    public static func parseMetadata(_ data: Data) -> [GmailMessageMeta] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        let s = Array(text.unicodeScalars)
        let decoder = JSONDecoder()
        var out: [GmailMessageMeta] = []
        var i = 0
        while i < s.count {
            guard s[i] == "{" else { i += 1; continue }
            var depth = 0, j = i, inString = false, escaped = false
            loop: while j < s.count {
                let c = s[j]
                if inString {
                    if escaped { escaped = false }
                    else if c == "\\" { escaped = true }
                    else if c == "\"" { inString = false }
                } else {
                    switch c {
                    case "\"": inString = true
                    case "{": depth += 1
                    case "}": depth -= 1; if depth == 0 { break loop }
                    default: break
                    }
                }
                j += 1
            }
            if depth == 0, j < s.count {
                let obj = String(String.UnicodeScalarView(s[i...j]))
                if let m = try? decoder.decode(GmailMessageMeta.self, from: Data(obj.utf8)) { out.append(m) }
                i = j + 1
            } else {
                i += 1
            }
        }
        return out
    }
}

import Foundation
import OSLog

/// The log a tester may attach to a report (GRE-580): this process's own unified log, subsystem
/// `com.greenwichsteps.farnsworth` only, rebuilt line by line from each format string so that ONLY
/// arguments logged `.public`, and plain numbers not marked private, are kept. Everything else becomes
/// `<private>`, whatever the reader happened to be able to see: on a Mac with private logging turned on,
/// `composedMessage` would carry the private values, and this never reads it.
enum FeedbackLog {
    static let subsystem = "com.greenwichsteps.farnsworth"

    enum Category { case string, data, int, uint, double, undefined }

    /// One `OSLogMessageComponent`: the literal text before a placeholder, the placeholder, and the
    /// argument as text. The last piece of a message has an empty placeholder and carries the tail.
    struct Piece {
        var literal: String
        var placeholder: String
        var category: Category
        var value: String?
    }

    static func render(_ pieces: [Piece]) -> String {
        pieces.map { piece in
            guard !piece.placeholder.isEmpty else { return piece.literal }
            return piece.literal + (keeps(piece) ? scrubbed(piece.value!) : "<private>")
        }.joined()
    }

    /// A second pass over the values that ARE kept (GRE-580 review I1): a line logged `.public` by
    /// mistake can still carry an address or a link, so anything shaped like one becomes `<private>`.
    /// Each kept value is cut to this many characters first, so no single value can make the patterns
    /// below slow (re-review M5).
    static let maxValueLength = 4_000

    /// Where a long value may be cut: never inside a token, so an address or link is never left half there.
    private static let cutDelimiters: Set<Character> = [" ", "\t", "\n", "\r", ",", ";", "\"", "'", "(", ")", "[", "]",
                                                        "{", "}", "<", ">"]

    static func scrubbed(_ value: String) -> String {
        guard value.count > maxValueLength else { return scrubAll(value) }
        // Cut at the last delimiter at or before the limit (security review): a cut inside "user@example.com"
        // would leave "user@exa", which no longer looks like an address. The partial token is dropped.
        let prefix = value.prefix(maxValueLength)
        let head = prefix.lastIndex(where: { cutDelimiters.contains($0) }).map { String(prefix[...$0]) } ?? ""
        var out = scrubAll(head)
        // Whatever token still ends the kept text, if it could be part of an address or link, goes too.
        let tailStart = out.lastIndex(where: { cutDelimiters.contains($0) }).map { out.index(after: $0) } ?? out.startIndex
        if out[tailStart...].contains(where: { "@/:.".contains($0) }) {
            out.replaceSubrange(tailStart..., with: "<private>")
        }
        return out + "<truncated>"
    }

    private static func scrubAll(_ value: String) -> String {
        var out = value
        for pattern in [#"[A-Za-z][A-Za-z0-9+.\-]*://[^\s"'<>]+"#, #"(?i)\bmailto:[^\s"'<>]+"#,
                        #"(?i)\bwww\.[^\s"'<>]+"#, #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#] {
            out = out.replacingOccurrences(of: pattern, with: "<private>", options: .regularExpression)
        }
        return out
    }

    private static func keeps(_ piece: Piece) -> Bool {
        guard piece.value != nil else { return false }
        let p = piece.placeholder.lowercased()
        if p.contains("private") || p.contains("sensitive") || p.contains("mask") { return false }
        switch piece.category {
        case .int, .uint, .double: return true
        case .string: return p.contains("public")
        // Data and objects of unknown shape are never attached, public or not.
        case .data, .undefined: return false
        }
    }

    /// The newest lines that fit both caps, oldest first.
    static func capped(_ lines: [String], maxLines: Int, maxBytes: Int) -> String {
        var kept: [String] = []
        var bytes = 0
        for line in lines.suffix(maxLines).reversed() {
            let size = line.utf8.count + (kept.isEmpty ? 0 : 1)
            if bytes + size > maxBytes { break }
            kept.append(line)
            bytes += size
        }
        return kept.reversed().joined(separator: "\n")
    }

    /// Lines since `since` (callers pass an hour ago), or nil when the store cannot be opened. Slow on a
    /// busy log; call it off the main actor.
    static func collect(since: Date, maxLines: Int = 300, maxBytes: Int = 32_768) -> String? {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
              let entries = try? store.getEntries(at: store.position(date: since),
                                                  matching: NSPredicate(format: "subsystem == %@", subsystem))
        else { return nil }
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "HH:mm:ss.SSS"
        var lines: [String] = []
        for case let entry as OSLogEntryLog in entries {
            let pieces = entry.components.map { c in
                Piece(literal: c.formatSubstring, placeholder: c.placeholder, category: category(c),
                      value: value(c))
            }
            lines.append("\(time.string(from: entry.date)) \(entry.category): \(render(pieces))")
        }
        return capped(lines, maxLines: maxLines, maxBytes: maxBytes)
    }

    private static func category(_ c: OSLogMessageComponent) -> Category {
        switch c.argumentCategory {
        case .string: .string
        case .data: .data
        case .int64: .int
        case .uInt64: .uint
        case .double: .double
        default: .undefined
        }
    }

    private static func value(_ c: OSLogMessageComponent) -> String? {
        switch c.argumentCategory {
        case .string: c.argumentStringValue
        case .int64: String(c.argumentInt64Value)
        case .uInt64: String(c.argumentUInt64Value)
        case .double: String(c.argumentDoubleValue)
        default: nil
        }
    }
}

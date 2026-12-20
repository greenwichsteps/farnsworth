import Foundation

/// A received message's HTML as plain text, for scripting's `read` and `thread` (GRE-655).
///
/// Not `SignatureChoice.previewText`, which was written for the user's own signature: its lazy
/// "`<style>` up to `</style>`" regexes rescan to the end of the input from every unclosed opening tag,
/// so a sender's HTML of 300,000 unclosed `<style>` tags ran well past two minutes on the main actor
/// (measured 2026-12-02). This is one forward pass, linear in the input, run off the main actor, and
/// reads at most `maxHTMLBytes`. No web view and no HTML parser, so nothing remote is ever loaded.
///
/// Same output rules as the signature preview: style, script and head go; `<br>` and the ends of
/// paragraph-like blocks become line breaks; other tags go; common and numeric entities decode;
/// runs of spaces collapse and blank lines drop. An unclosed tag, comment or style block ends the text.
enum ReceivedMailText {
    /// UTF-8 bytes of HTML read. Ordinary mail is far below this; past it the rest is not shown.
    static let maxHTMLBytes = 1_000_000

    static func text(_ html: String?) async -> String {
        guard let html, !html.isEmpty else { return "" }
        return await Task.detached(priority: .userInitiated) { convert(html) }.value
    }

    private static let lt = UInt8(ascii: "<"), gt = UInt8(ascii: ">"), slash = UInt8(ascii: "/")
    private static let amp = UInt8(ascii: "&"), semi = UInt8(ascii: ";"), newline = UInt8(ascii: "\n")
    private static let skipped: Set<[UInt8]> = [Array("style".utf8), Array("script".utf8), Array("head".utf8)]
    private static let blockEnds: Set<[UInt8]> = Set(["p", "div", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6",
                                                      "blockquote"].map { Array($0.utf8) })
    private static let br = Array("br".utf8)

    static func convert(_ html: String) -> String {
        let input = Array(html.utf8.prefix(maxHTMLBytes))
        let stripped = stripTags(input)
        let decoded = decodeEntities(stripped)
        let text = String(decoding: decoded, as: UTF8.self)
        return text.components(separatedBy: .newlines)
            .map(collapseSpaces)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    // MARK: Tags

    private static func stripTags(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            guard b[i] == lt else { out.append(b[i]); i += 1; continue }
            if starts(b, at: i, with: Array("<!--".utf8)) {
                guard let end = find(Array("-->".utf8), in: b, from: i + 4) else { break }
                i = end + 3
                continue
            }
            guard let close = b[(i + 1)...].firstIndex(of: gt) else { break }
            let (closing, name) = tagName(b, from: i + 1, to: close)
            i = close + 1
            if name == br {
                out.append(newline)
            } else if closing, blockEnds.contains(name) {
                out.append(newline)
            } else if !closing, skipped.contains(name) {
                // Everything up to the matching end tag goes, and the end tag with it.
                guard let end = findEndTag(name, in: b, from: i),
                      let after = b[end...].firstIndex(of: gt) else { break }
                i = after + 1
            }
        }
        return out
    }

    private static func tagName(_ b: [UInt8], from start: Int, to end: Int) -> (closing: Bool, name: [UInt8]) {
        var k = start
        let closing = k < end && b[k] == slash
        if closing { k += 1 }
        var name: [UInt8] = []
        while k < end, isAlnum(b[k]), name.count < 16 { name.append(lower(b[k])); k += 1 }
        return (closing, name)
    }

    /// The index of `</name` (any case, followed by a non-name byte), or nil.
    private static func findEndTag(_ name: [UInt8], in b: [UInt8], from start: Int) -> Int? {
        var j = start
        while j + 1 + name.count < b.count {
            if b[j] == lt, b[j + 1] == slash {
                var match = true
                for (n, c) in name.enumerated() where lower(b[j + 2 + n]) != c { match = false; break }
                let next = j + 2 + name.count
                if match, next >= b.count || !isAlnum(b[next]) { return j }
            }
            j += 1
        }
        return nil
    }

    // MARK: Entities

    private static let named: [String: String] = ["nbsp": "\u{00A0}", "lt": "<", "gt": ">", "quot": "\"",
                                                  "apos": "'", "amp": "&"]

    private static func decodeEntities(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            guard b[i] == amp, let end = b[(i + 1)..<min(b.count, i + 12)].firstIndex(of: semi),
                  let scalar = entity(String(decoding: b[(i + 1)..<end], as: UTF8.self)) else {
                out.append(b[i]); i += 1; continue
            }
            out.append(contentsOf: Array(scalar.utf8))
            i = end + 1
        }
        return out
    }

    private static func entity(_ body: String) -> String? {
        if let text = named[body.lowercased()] { return text }
        guard body.hasPrefix("#") else { return nil }
        let digits = body.dropFirst()
        let code: UInt32?
        if digits.first == "x" || digits.first == "X" {
            code = UInt32(digits.dropFirst(), radix: 16)
        } else {
            code = UInt32(digits)
        }
        guard let code, code != 0, let scalar = Unicode.Scalar(code) else { return nil }
        return String(Character(scalar))
    }

    // MARK: Helpers

    private static func collapseSpaces(_ line: String) -> String {
        var out = String.UnicodeScalarView()
        var pendingSpace = false
        for u in line.unicodeScalars {
            if u == " " || u == "\t" || u == "\u{00A0}" {
                pendingSpace = true
            } else {
                if pendingSpace, !out.isEmpty { out.append(" ") }
                pendingSpace = false
                out.append(u)
            }
        }
        return String(out)
    }

    private static func starts(_ b: [UInt8], at i: Int, with p: [UInt8]) -> Bool {
        i + p.count <= b.count && b[i..<(i + p.count)].elementsEqual(p)
    }

    /// Linear: the first byte of the pattern is never repeated inside it for the patterns used here.
    private static func find(_ p: [UInt8], in b: [UInt8], from start: Int) -> Int? {
        var j = start
        while j + p.count <= b.count {
            if b[j] == p[0], starts(b, at: j, with: p) { return j }
            j += 1
        }
        return nil
    }

    private static func isAlnum(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
    }

    private static func lower(_ c: UInt8) -> UInt8 { c >= 0x41 && c <= 0x5A ? c + 32 : c }
}

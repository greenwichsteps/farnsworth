import XCTest

/// No em-dash in anything the app shows (founder, 2026-11-03), the app's half of the site's
/// `copy.spec.ts` rule. Read from the source, since copy is scattered across views as string literals:
/// every line of `Sources/` outside a comment is checked for an em-dash inside quotes.
final class NoEmDashInCopyTests: XCTestCase {
    func testNoStringLiteralInTheAppHasAnEmDash() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50, "found the sources")
        var bad: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() {
                if Self.quotedText(line).contains("\u{2014}") { bad.append("\(file.lastPathComponent):\(i + 1)") }
            }
        }
        XCTAssertEqual(bad, [], "em-dash in app copy")
    }

    /// American spelling in everything the app shows (founder, 2026-11-09: "Color"), the app's half of the
    /// site's rule in `copy.spec.ts`. Same scan as the em-dash rule; whole words, so `colorize` passes.
    func testNoStringLiteralInTheAppUsesABritishSpelling() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50, "found the sources")
        var bad: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() {
                if let word = Self.britishSpelling(in: Self.quotedText(line)) {
                    bad.append("\(file.lastPathComponent):\(i + 1) \(word)")
                }
            }
        }
        XCTAssertEqual(bad, [], "British spelling in app copy")
    }

    /// Copy consistency: the app's strings say "closed beta" (founder, 2026-12-11). Where the sign-in stands with
    /// Google is explained in full on the site's questions page, so the app does not repeat half of it.
    func testNoStringLiteralInTheAppMentionsGooglesReviewOfFarnsworth() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 50, "found the sources")
        var bad: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where Self.namesGooglesReview(Self.quotedText(line)) {
                bad.append("\(file.lastPathComponent):\(i + 1)")
            }
        }
        XCTAssertEqual(bad, [], "app copy names Google's review; say \"closed beta\"")
    }

    func testTheReviewCheckCatchesTheWaysItWasSaid() {
        XCTAssertTrue(Self.namesGooglesReview("Free while Google reviews Farnsworth"))
        XCTAssertTrue(Self.namesGooglesReview("Until the review is done, Google signs you out"))
        XCTAssertTrue(Self.namesGooglesReview("Google's security review"))
        XCTAssertTrue(Self.namesGooglesReview("until Google verifies Farnsworth"))
        XCTAssertFalse(Self.namesGooglesReview("Free during the closed beta. Until the beta ends, Google signs you out once a week."))
        XCTAssertFalse(Self.namesGooglesReview("Can we move the review to Thursday?"), "the showcase's sample mail")
    }

    static func namesGooglesReview(_ text: String) -> Bool {
        text.range(of: #"reviews? (Farnsworth|the app)|security review|the review is done|verif(y|ies|ied) Farnsworth"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    func testTheSpellingCheckCatchesTheCommonCases() {
        XCTAssertEqual(Self.britishSpelling(in: "Label Colour"), "Colour")
        XCTAssertEqual(Self.britishSpelling(in: "was cancelled"), "cancelled")
        XCTAssertEqual(Self.britishSpelling(in: "grey text"), "grey")
        XCTAssertNil(Self.britishSpelling(in: "Label color, canceled, gray, analysis"))
    }

    /// The first British spelling in `text`, or nil. The words Farnsworth's copy is likely to use.
    static func britishSpelling(in text: String) -> String? {
        let pattern = #"\b(colour\w*|grey\w*|cancell(ed|ing)|behaviour\w*|favourite\w*|organis(e|ed|es|ing|ation|ations)|recognis(e|ed|es|ing)|realis(e|ed|es|ing)|centre\w*|licence\w*|honour\w*|labell(ed|ing)|travell(ed|ing|er)|catalogue\w*|dialogue\w*|modell(ed|ing)|signall(ed|ing)|judgement\w*|whilst|programme\w*|customis\w*|personalis\w*|summaris\w*|prioritis\w*|authoris\w*|synchronis\w*|optimis\w*|apologis\w*)\b"#
        guard let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(text[range])
    }

    /// The scanner itself: quoted text only, a `//` inside a string (a URL) is not a comment, an escaped
    /// quote does not end the string, and a comment's dash is ignored.
    func testQuotedTextReadsOnlyWhatIsInsideStrings() {
        XCTAssertEqual(Self.quotedText(#"Text("a — b") // c — d"#), "a — b")
        XCTAssertEqual(Self.quotedText(#"let u = "https://x" + "y — z""#), "https://xy — z")
        XCTAssertEqual(Self.quotedText(#"f("say \"hi\" — ok")"#), #"say \"hi\" — ok"#)
        XCTAssertEqual(Self.quotedText("/// a doc comment — fine"), "")
    }

    /// What sits inside string literals on one line, up to a `//` comment outside one.
    static func quotedText(_ line: String) -> String {
        var out = "", inString = false, escaped = false
        var prev: Character = " "
        for ch in line {
            if inString {
                if escaped { escaped = false; out.append(ch) }
                else if ch == "\\" { escaped = true; out.append(ch) }
                else if ch == "\"" { inString = false }
                else { out.append(ch) }
            } else {
                if ch == "/" && prev == "/" { break }
                if ch == "\"" { inString = true }
            }
            prev = ch
        }
        return out
    }
}

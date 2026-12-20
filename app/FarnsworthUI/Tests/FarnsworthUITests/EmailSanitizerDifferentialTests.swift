import XCTest
@testable import FarnsworthUI

/// The linear-time `EmailSanitizer.stripped` (2026-10-14) against the regex version it replaced, kept in
/// this target as `EmailSanitizerOracle`: the SAME output, byte for byte, over the existing tests' inputs,
/// ordinary newsletter mail, the malformed and hostile shapes that made the regexes super-linear, the
/// Unicode corners of ICU's case folding, `\b` and `\s`, and a seeded fuzz over the tokens every pass
/// looks for. Whatever the old version removed, the new one removes; whatever it kept, the new one keeps.
///
/// **Non-joining cuts (perf/p1b, founder decision pending).** A cut that would join the text either
/// side of it into one name now leaves an invisible U+2060 WORD JOINER (`Unit.wouldJoin`), so
/// "the same output" here means: the same once the joiners are taken out. The inputs where a join used
/// to REASSEMBLE something (`<inp<link>ut>` into `<input>`) are the deliberate exceptions, each pinned in
/// `testCutsThatUsedToJoinNoLongerDo`, and the fuzzes check the invariant that replaces them.
final class EmailSanitizerDifferentialTests: XCTestCase {
    /// The joiner taken out, and looked for, one Unicode scalar at a time: on macOS 15 a `String` search does not
    /// find a joiner that has a combining accent after it.
    static let joiner: Unicode.Scalar = "\u{2060}"
    static func withoutJoiners(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter { $0 != joiner }))
    }

    private func assertSame(_ input: String, file: StaticString = #filePath, line: UInt = #line) {
        let old = EmailSanitizerOracle.stripped(input)
        let new = Self.withoutJoiners(EmailSanitizer.stripped(input))
        XCTAssertEqual(new, old, "input: \(input.debugDescription)", file: file, line: line)
    }

    /// A TERMINATED element tag (`<input ...>`, `<script ...>`, ...: the shape every element pass removes)
    /// in `s`, if any. An unterminated `<input` with no `>` after it is not one; both versions keep those.
    static let terminatedElement = try! NSRegularExpression(
        pattern: "(?i)<(?:script|iframe|object|embed|form|applet|textarea|select|input|link|base)\\b[^>]*>")
    /// Whether `s` holds a joiner a CUT left, as opposed to the one every `content\u{2060}editable` carries.
    static func hasCutJoiner(_ s: String) -> Bool {
        s.replacingOccurrences(of: "content\u{2060}editable", with: "", options: [.caseInsensitive, .literal])
            .unicodeScalars.contains(joiner)
    }

    static func hasTerminatedElement(_ s: String) -> Bool {
        terminatedElement.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Every input `EmailSanitizerTests` and `SanitizedEmailIsNotEditableTests` feed it.
    static let existingTestInputs = [
        "<p>hi</p><script>alert(1)</script>",
        "<img src=\"x\" onerror=\"alert(1)\">",
        "<iframe src=x></iframe><object></object><embed><form action=/><input></form>",
        "<link rel=stylesheet href=x><base href=y><meta http-equiv=\"refresh\" content=\"0;url=z\">",
        "<a href=\"javascript:alert(1)\">x</a>",
        "<style>.a{color:red}</style><p style=\"color:blue\">hi</p><table><tr><td>c</td></tr></table>",
        "",
        "<p>a</p><input type=text value=v><textarea name=t>typed</textarea><select><option>one</option></select><p>b</p>",
        "<textarea><select>x",
        "<div contenteditable id=d>x</div>", "<div contenteditable=\"true\" id=d>x</div>",
        "<div contenteditable='true' id=d>x</div>", "<div contenteditable=true id=d>x</div>",
        "<div ContentEditable=\"plaintext-only\" id=d>x</div>", "<div contenteditable = \"\" id=d>x</div>",
        "<style>p{-webkit-user-modify:read-write}</style><p style=\"user-modify: read-write\">x</p>",
        "<p>Please select an input and use the textarea; it is contenteditable.</p>",
        "<p>mail</p><textarea id=ta>x</textarea>", "<p>mail</p><input id=in type=text value=x>",
        "<p>mail</p><select id=se><option>x</option></select>",
        "<p>mail</p><div id=ce contenteditable=true tabindex=0>x</div>",
        "<p>mail</p><div id=um tabindex=0 style=\"-webkit-user-modify:read-write\">x</div>",
    ]

    static let handPicked = [
        // element passes
        "<SCRIPT type=text/javascript>a</SCRIPT >b", "<script>a</script\n>b</script>c", "<script >a</scriptx>b",
        "<script<script<script>x</script>", "<script</script>",
        "<script x=\">\">y</script>", "<scripts>a</scripts>", "<script-x>a</script>", "<script_x>",
        "<scriptя>", "<script\u{301}>a</script>", "<ſcript>a</ſcript>", "<ſcript>a</script>", "<SCRİPT>",
        "<iframe src=x>", "<iframe></iframe></iframe>", "<object><object>x</object>y</object>",
        "<form><input name=a><textarea>t</textarea></form>z", "<select><option>1<select>2</select>3</select>",
        "<input>", "<input", "<inputs>", "<INPUT\ttype=x>", "<embed src=x", "<applet>a</applet  >",
        // a cut next to a tag a later pass removes (the per-pass tag scan must be redone)
        "<scr<script></script> ipt>", "<a<script></script>><link x>", "<a <li contenteditable=\"x\" nk href=y>",
        // link, base, meta
        "<link rel=x>", "<LINK", "<link<link>", "<base href=y><basefont>", "<linkx>", "<lin\u{212A} href=x>",
        "<meta http-equiv=refresh content=0>", "<meta http-equiv = 'refresh'>", "<meta http-equiv=\"Refresh\"",
        "<meta content=0 http-equiv=REFRESH>", "<meta name=x><meta http-equiv=refresh>",
        "<meta x>http-equiv=refresh>", "<meta http-equiv=refreſh>", "<meta http-equiv=refreshttp-equiv=refresh>",
        "<meta <meta http-equiv=refresh>", "<metas http-equiv=refresh>", "<meta http-equiv=x>",
        // contenteditable
        "<a contenteditable contenteditable>", "<a contenteditable=x contenteditable='y' contenteditable=\"z\">",
        "<b <a contenteditable>", "<a\u{A0}contenteditable>", "<a\u{85}contenteditable>", "<a\u{3000}contenteditable>",
        "<a\u{200B}contenteditable>", "<acontenteditable>", "< a contenteditable>", "<1 contenteditable>",
        "<ſ contenteditable>", "<\u{212A} contenteditable>", "<a contenteditable=\"x>y\" contenteditable>",
        "<a contenteditable=\"unclosed contenteditable>", "<a contenteditable='>", "<a contenteditable=>",
        "<a contenteditable= >", "<a contenteditable =\n\"v\" b>", "<a x> contenteditable", "text contenteditable",
        "<a contenteditable=<b contenteditable x>", "<a contenteditable=😀x contenteditable>",
        "<A CONTENTEDITABLE=TRUE>", "<a\ncontenteditable\n=\ntrue>",
        "<a contenteditable contenteditable=\"<b contenteditable x\">",
        // user-modify, handlers, URLs
        "-webkit-user-modify : read-write", "user-modify\n:x", "USER-MODIFY:", "user-modify", "uſer-modify:",
        "<a onclick=\"x\" onload='y' onz=w onq>", "<a\nONCLICK = x>", "<a on=x>", "<a onx=\"", "<a onx='y", "<a onx= >",
        "<a onñ=x>", "<a on_x=1>", "JaVaScRiPt:x", "javaſcript:", "java\u{301}script:",
        // mixed Unicode
        "😀<script>😀</script>😀", "é<input é>é", "\u{0}<script>\u{0}",
    ]

    func testTheExistingTestsInputs() { Self.existingTestInputs.forEach { assertSame($0) } }

    func testHandPickedCorners() { Self.handPicked.forEach { assertSame($0) } }

    func testTheProbesHostileShapesAndANewsletter() {
        for (_, unit) in SanitizerPerfProbeTests.hostileShapes {
            for bytes in [1, 7, 64, 700, 3000] { assertSame(SanitizerPerfProbeTests.hostile(unit, bytes: bytes)) }
        }
        let newsletter = SanitizerPerfProbeTests.newsletter(bytes: 64 * 1024)
        assertSame(newsletter)
        // The same newsletter with one of everything hostile scattered through it.
        var mixed = newsletter
        for (k, bad) in (Self.existingTestInputs + Self.handPicked).enumerated() {
            let at = mixed.index(mixed.startIndex, offsetBy: (k * 977) % mixed.count)
            mixed.insert(contentsOf: bad, at: at)
        }
        assertSame(mixed)
    }

    /// Every input whose cut used to JOIN text into something, old output and new, pinned. The old joined
    /// `<inp` + `ut>` into a live `<input>` (or `<script>`, `<iframe>`, `<textarea>`) AFTER the element
    /// passes had run, by every kind of cut (an element, `<link>`, an event handler, a `contenteditable`,
    /// and the single pass's value-ending difference); the new leaves `<inp\u{2060}ut>`, an unknown
    /// element. Where the old's join happened to feed a later pass that removed MORE (`<ifr<script>
    /// </script>ame>` became `<iframe>` and was then removed whole), the new keeps the harmless
    /// unknown element instead, so what was inside it shows as ordinary text in the flow of the email.
    /// That is no new capability: a sender can write the same text plainly.
    static let joins: [(input: String, old: String, new: String)] = [
        ("<inp contenteditableut>", "<input>", "<inp\u{2060}ut>"),
        ("<scr contenteditableipt>", "<script>", "<scr\u{2060}ipt>"),
        ("<inp<link>ut>", "<input>", "<inp\u{2060}ut>"),
        ("<inp con contenteditabletenteditable=\"<b contenteditable=\"ut autofocus>", "<inp autofocus>",
         "<inp con\u{2060}tenteditable=\"<b autofocus>"),
        ("<textare con contenteditabletenteditable=\"<b contenteditable=\"a>typed</textarea>", "<textare>typed</textarea>",
         "<textare con\u{2060}tenteditable=\"<b>typed</textarea>"),
        ("<ifram con contenteditabletenteditable=\"<b contenteditable=\"e src=x>", "<ifram src=x>",
         "<ifram con\u{2060}tenteditable=\"<b src=x>"),
        ("<scrip con contenteditabletenteditable=\"<b contenteditable=\"t>alert(1)</script>", "<scrip>alert(1)</script>",
         "<scrip con\u{2060}tenteditable=\"<b>alert(1)</script>"),
        ("<scr<script></script>ipt>alert(1)</script>", "alert(1)</script>", "<scr\u{2060}ipt>alert(1)</script>"),
        ("<ifr<script></script>ame src=x></iframe>", "", "<ifr\u{2060}ame src=x></iframe>"),
        ("<inp<textarea></textarea>ut>", "", "<inp\u{2060}ut>"),
        ("<a <li contenteditable=\"x\"nk href=y>", "<a ", "<a <li\u{2060}nk href=y>"),
        ("<a <me contenteditable=\"\"ta http-equiv=refresh>", "<a ", "<a <me\u{2060}ta http-equiv=refresh>"),
        ("<a <ba contenteditable=''se href=z>", "<a ", "<a <ba\u{2060}se href=z>"),
        // A cut joining text into an ATTRIBUTE, not a tag: `<a contenteditable>` is never produced.
        ("<a<link>contenteditable>", "<acontenteditable>", "<a\u{2060}content\u{2060}editable>"),
        // The old turned these two into a LIVE `contenteditable` attribute after its pass had run.
        ("<a <link>contenteditable>", "<a contenteditable>", "<a \u{2060}content\u{2060}editable>"),
        ("<a href=\"x\"<link>contenteditable>", "<a href=\"x\"contenteditable>", "<a href=\"x\"\u{2060}content\u{2060}editable>"),
        ("<a con contenteditabletenteditable>", "<a>", "<a con\u{2060}tenteditable>"),
        ("<a con con contenteditabletenteditabletenteditable x>", "<a x>", "<a con con\u{2060}tenteditabletenteditable x>"),
        ("<a con contenteditabletenteditable=\"<b contenteditable x\">", "<a>", "<a con\u{2060}tenteditable=\"<b x\">"),
        ("<a con contenteditabletenteditable=\"<b contenteditable=\"q\" x\">", "<a>", "<a con\u{2060}tenteditable=\"<b x\">"),
        ("<a contenteditable contenteditable=\"<b contenteditable='\"' x\">", "<a>", "<a\u{2060}' x\">"),
        ("<a contentEditable\u{301}>", "<a\u{301}>", "<a\u{2060}\u{301}>"),
    ]

    func testCutsThatUsedToJoinNoLongerDo() {
        for j in Self.joins {
            XCTAssertEqual(EmailSanitizerOracle.stripped(j.input), j.old, j.input)
            XCTAssertEqual(EmailSanitizer.stripped(j.input), j.new, j.input)
            XCTAssertFalse(Self.hasTerminatedElement(j.new), j.input)
        }
    }

    /// Random strings over the tokens the passes look for, seeded so a failure reproduces: never a
    /// terminated element tag, and the old output (joiners aside) except where the old joined.
    func testSeededFuzz() {
        let tokens = ["<", ">", "/", "</", " ", "\n", "\u{A0}", "=", "\"", "'", ":", "-", "x", "a", "B", "ſ", "\u{212A}",
                      "\u{301}", "😀", "é", "script", "SCRIPT", "textarea", "iframe", "select", "form", "input",
                      "link", "base", "meta", "http-equiv", "refresh", "content", "contenteditable", "con",
                      "tenteditable", "on", "onclick", "javascript:", "user-modify", "-webkit-"]
        var rng = SplitMix64(seed: 0x5A71_7E55)
        var same = 0
        for _ in 0..<20_000 {
            let n = Int(rng.next() % 40) + 1
            var s = ""
            for _ in 0..<n { s += tokens[Int(rng.next() % UInt64(tokens.count))] }
            let new = EmailSanitizer.stripped(s)
            if Self.hasTerminatedElement(new) { XCTFail("a terminated element: \(s.debugDescription) -> \(new.debugDescription)") }
            if Self.withoutJoiners(new) == EmailSanitizerOracle.stripped(s) {
                same += 1
            } else if !Self.hasCutJoiner(new) {
                // A difference is allowed only where a CUT was followed directly by a name character:
                // exactly where `Unit.wouldJoin` leaves a joiner. (The inputs here hold no U+2060.)
                XCTFail("differs with no joined cut: \(s.debugDescription) -> \(new.debugDescription)")
            }
        }
        // Seed fixed: the other one is an input where the old version joined. (It read 19,996 until 2026-12-20,
        // when a `String` search missed the joiner before a combining accent in three inputs.)
        XCTAssertEqual(same, 19_999)
    }

    /// `contenteditable` inside tags, many to a tag, with every kind of value, so long as no VALUE holds a
    /// `<` and no cut is followed directly by a word (which the old joined, see `joins`): exactly the old
    /// output, joiners aside.
    func testContentEditableFuzzIsExactWhenNoValueHoldsALessThan() {
        // Every attribute is followed by whitespace, `>` or a value, so no cut is followed by a word.
        let tokens = ["<a", "<b", "<", "a ", ">", " ", "\n", "\u{A0}", " contenteditable ", " CONTENTEDITABLE>",
                      "\ncontenteditable\u{A0}", "=v ", "=\"v x\" ", "= 'q' ", "=\"a>b\" ", "x ", "\"", "'"]
        var rng = SplitMix64(seed: 0xC0E7)
        for _ in 0..<40_000 {
            let n = Int(rng.next() % 30) + 1
            var s = ""
            for _ in 0..<n { s += tokens[Int(rng.next() % UInt64(tokens.count))] }
            assertSame(s)
        }
    }

    /// The single `contenteditable` pass's known difference from the old repeat (perf/p1, a value ending
    /// in a different place when it holds `<` and another `contenteditable`) is now pinned in `joins`
    /// with the rest. What still holds over the adversarial alphabet: no attribute survives in a tag.
    func testNoContentEditableAttributeSurvives() throws {
        let attribute = try NSRegularExpression(pattern: "(?i)<[a-z][^>]*?\\scontenteditable")
        func noAttributeLeft(_ s: String) -> Bool {
            attribute.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) == nil
        }
        // And over the adversarial alphabet: whatever the new output is, no attribute survives in a tag.
        let tokens = ["<a", "<b", "<", "a", ">", " ", "\n", "=", "\"", "'", "con", "tenteditable", "contenteditable",
                      " contenteditable", "x"]
        var rng = SplitMix64(seed: 0xD1FF)
        for _ in 0..<40_000 {
            let n = Int(rng.next() % 30) + 1
            var s = ""
            for _ in 0..<n { s += tokens[Int(rng.next() % UInt64(tokens.count))] }
            let out = EmailSanitizer.stripped(s)
            if !noAttributeLeft(out) { XCTFail("an attribute survived: \(s.debugDescription) -> \(out.debugDescription)") }
        }
    }

    /// Over strings built from tag-name FRAGMENTS and every kind of cut that could join them (an element,
    /// `<link>`, an event handler, a `contenteditable`, a value holding `<`): the output NEVER holds a
    /// terminated element tag. The old version failed this (`<inp<link>ut>`); see `joins`.
    func testNoCutReassemblesAnElement() {
        let tokens = ["<inp", "ut", "<scr", "ipt", "<ifram", "e", "<textare", "a", "<li", "nk", "<b", "<", ">", " ",
                      "=", "\"", "'", "con", "tenteditable", " contenteditable", "contenteditable", "<link>",
                      "</script>", "<script></script>", " onx=\"1\"", "\nonclick=1", "x",
                      "<a <link>contenteditable", "user-mo", "dify:", "<me", "ta http-equiv=refresh", "<style>p{"]
        let attribute = try! NSRegularExpression(pattern: "(?i)<[a-z][^>]*?\\scontenteditable")
        let userModify = try! NSRegularExpression(pattern: "(?i)user-modify\\s*:")
        let refresh = try! NSRegularExpression(pattern: "(?i)<meta\\b[^>]*http-equiv\\s*=\\s*[\"']?refresh[^>]*>")
        func has(_ re: NSRegularExpression, _ s: String) -> Bool {
            re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
        var rng = SplitMix64(seed: 0xE1E7)
        var oldFailed = 0
        for _ in 0..<40_000 {
            let n = Int(rng.next() % 30) + 1
            var s = ""
            for _ in 0..<n { s += tokens[Int(rng.next() % UInt64(tokens.count))] }
            let new = EmailSanitizer.stripped(s)
            if Self.hasTerminatedElement(new) { XCTFail("reassembled: \(s.debugDescription) -> \(new.debugDescription)") }
            if has(attribute, new) { XCTFail("contenteditable in a tag: \(s.debugDescription) -> \(new.debugDescription)") }
            if has(userModify, new) { XCTFail("user-modify: \(s.debugDescription) -> \(new.debugDescription)") }
            if has(refresh, new) { XCTFail("meta refresh: \(s.debugDescription) -> \(new.debugDescription)") }
            if Self.hasTerminatedElement(EmailSanitizerOracle.stripped(s)) { oldFailed += 1 }
        }
        XCTAssertGreaterThan(oldFailed, 0, "the alphabet must reach the old version's joins, or this proves nothing")
        print("reassembly fuzz: the old version reassembled an element in \(oldFailed) of 40000")
    }

    // MARK: the hand-written character classes equal ICU's

    func testSpaceIsICUsBackslashS() throws {
        let re = try NSRegularExpression(pattern: "^\\s$")
        for c in UInt16(0)...UInt16.max where !(0xD800...0xDFFF).contains(c) {
            let s = String(utf16CodeUnits: [c], count: 1)
            let icu = re.firstMatch(in: s, range: NSRange(location: 0, length: 1)) != nil
            XCTAssertEqual(EmailSanitizer.Unit.isSpace(c), icu, String(format: "U+%04X", c))
        }
    }

    func testTagNameStartIsICUsCaseInsensitiveAToZ() throws {
        let re = try NSRegularExpression(pattern: "(?i)^[a-z]$")
        for c in UInt16(0)...UInt16.max where !(0xD800...0xDFFF).contains(c) {
            let s = String(utf16CodeUnits: [c], count: 1)
            let icu = re.firstMatch(in: s, range: NSRange(location: 0, length: 1)) != nil
            XCTAssertEqual(EmailSanitizer.Unit.isTagNameStart(c), icu, String(format: "U+%04X", c))
        }
    }

    /// Every BMP character, in turn, in each position of `contenteditable`: ICU accepts it there exactly
    /// when the hand-written check does.
    func testContentEditableLettersAreICUs() throws {
        let re = try NSRegularExpression(pattern: "(?i)^contenteditable$")
        let word = Array("contenteditable".utf16)
        for k in word.indices {
            for c in UInt16(0)...UInt16.max where !(0xD800...0xDFFF).contains(c) {
                var w = word
                w[k] = c
                let s = String(utf16CodeUnits: w, count: w.count)
                let icu = re.firstMatch(in: s, range: NSRange(location: 0, length: w.count)) != nil
                if icu != EmailSanitizer.Unit.endsWithContentEditable(w) {
                    XCTFail(String(format: "U+%04X at %d", c, k))
                }
            }
        }
    }
}

/// A small seeded generator, so the fuzz is the same on every run.
struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

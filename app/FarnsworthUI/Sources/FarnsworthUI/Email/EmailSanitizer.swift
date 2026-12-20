import Foundation

/// Defense-in-depth sanitizer for untrusted email HTML. NOT the primary guard:
/// JavaScript-off + the WKContentRuleList + the injected CSP are the enforcement.
/// This is a regex backstop (not a DOM parser) that neutralizes active elements
/// before the HTML reaches WebKit. `<style>` and inline `style=` are kept (CSS cannot
/// execute JS, and remote CSS loads are blocked by the CSP and the rule list).
public enum EmailSanitizer {
    /// The CSP for one message (GRE-188 §6.2). Only `img-src` varies: `data:` for the embedded images every
    /// message may show, plus `https:` once the user allows remote images. Everything else falls to
    /// `default-src 'none'`, so remote CSS, fonts, media and frames stay blocked either way.
    ///
    /// **`http:` was allowed until 2026-09-23 and is not any more** (GRE-467 item 2, founder decision).
    /// Cleartext is not merely weaker here, it is a different exposure: it was measured loading from a
    /// non-loopback LAN address, so an allowed sender could make blind GETs at devices on the reader's
    /// own network, and anyone on the path could see which messages were opened and when. The cost is
    /// images in a minority of old newsletters, which degrade to the broken-image state rather than to
    /// anything silent.
    static func csp(for policy: ImagePolicy) -> String {
        let imgSrc: String
        switch policy {
        case .embeddedOnly: imgSrc = "data:"
        case .remoteAllowed: imgSrc = "data: https:"
        }
        return "default-src 'none'; style-src 'unsafe-inline'; img-src \(imgSrc); base-uri 'none'; form-action 'none'"
    }
    /// Images (GRE-541, 2026-11-02): one with no declared size fits its container (`max-width:100%`).
    /// One with a declared, non-percentage `width` keeps that size, capped at the PANE (`100vw`, with
    /// its padding and border inside the cap): a percentage max-width made it "compressible" in table
    /// layout, and a Shopify receipt's 60×60 photo was squeezed to 19 pt beside its description.
    /// Measured on 176 of the founder's emails at 600 and 420 pt: squeezed images 81→35 and 98→16,
    /// distorted 137→81 and 153→84, overflowing emails unchanged (29, 65). NOT `height:auto`: with
    /// remote images blocked it collapsed every unloaded image's reserved height (distortion went UP).
    static let baseStyle = "html{font:14px -apple-system,system-ui,sans-serif;color:#121317;background:#fff}"
        + "body{margin:0;padding:12px 0;overflow-wrap:break-word}img{max-width:100%}"
        + "img[width]:not([width$=\"%\"]){max-width:100vw;box-sizing:border-box}a{color:#3B3BD9}"

    public static func document(fromEmailHTML raw: String, imagePolicy: ImagePolicy) -> String {
        "<!doctype html><html><head><meta charset=\"utf-8\">"
            + "<meta http-equiv=\"Content-Security-Policy\" content=\"\(csp(for: imagePolicy))\">"
            + "<style>\(baseStyle)</style></head><body>\(stripped(raw))</body></html>"
    }

    /// The stripping ALONE, with no document around it (GRE-189).
    ///
    /// Printing concatenates several messages into ONE document, so it needs each body as a fragment;
    /// nesting a full `<!doctype html>` per message inside another would be malformed and would carry
    /// several conflicting CSP metas.
    ///
    /// Split out as a pure refactor of a file this repo treats as a security surface, so it is proved
    /// rather than asserted: `EmailSanitizerTests` pins that `document` is exactly the wrapper around
    /// this, over the whole hostile corpus. The enforcement is unchanged either way — JavaScript-off,
    /// the rule list and the CSP are what block, and this was always the backstop.
    ///
    /// **Linear time (2026-10-14).** This runs on the main thread when an email opens, so its cost on
    /// HOSTILE input matters as much as on ordinary mail. Until then it was a list of regex
    /// replacements, and several of them (`<tag\b[^>]*>.*?</tag\s*>` with no closer, `<tag\b[^>]*>`
    /// with no `>`, the `contenteditable` lookahead, the meta refresh) retried a scan to the END of the
    /// string from every opener: 64 KB of `<script ` took 7 s, quadrupling per doubling. Each pass now
    /// finds its short TOKENS with a regex (`<script\b`, `</script\s*>`, ...: ICU's own case folding,
    /// `\b` and `\s`, so `<ſcript` matches exactly as before) and does the long-range part (the next
    /// `>`, the next closer) with forward-only cursors, and a pass whose tag is absent is skipped (a
    /// 1 MB newsletter: 78 ms to 26 ms). The output is the regex version's, joiners (below) aside,
    /// which `EmailSanitizerDifferentialTests` proves over a hostile and ordinary corpus plus a fuzz, with
    /// the old version kept in the test target as the oracle; the adversarial exceptions are pinned there
    /// in `joins`.
    ///
    /// **Cuts do not join (perf/p1b).** Passes run in order and an earlier pass never runs again, so in
    /// the regex version a later cut could complete what an earlier pass removes: `<inp contenteditableut>`
    /// and `<inp<link>ut>` became a live `<input>`, `<a <link>contenteditable>` a live attribute. Every
    /// cut now leaves an invisible word joiner where it would otherwise join two names
    /// (`Unit.wouldJoin`), so `<inp\u{2060}ut>` is an unknown element. One linear pass, no repeat. Ordinary
    /// mail renders the same: the joiner is invisible, and none is added before whitespace or a tag edge.
    /// `contenteditable` written where the `\s`-anchored attribute pass cannot see it (straight after a
    /// quoted value, after `/`, past a `>` inside a value) is closed by the last pass below. Still open,
    /// and needing a real tokenizer: a `>` inside a value that a LATER pass removes, which hid what
    /// follows from an earlier pass, for the patterns other than `contenteditable`.
    public static func stripped(_ raw: String) -> String {
        var h = Text(raw)
        // Which of the tags below appear at all, from ONE scan, so ordinary mail skips the passes for
        // the rest. Rescanned whenever a pass changed anything, so the skip never depends on the argument
        // that a non-joining cut cannot create a tag. Skipping a pass that would find nothing changes no output.
        var present = h.tagsPresent()
        func ran(_ changed: Bool) { if changed { present = h.tagsPresent() } }
        // `textarea` and `select` (and `input`, below) since 2026-10-14 (founder): outside a `<form>` they
        // survived, and with JavaScript off they still focus and take typing, where the Gmail preset's
        // single keys must not act (GRE-404). Nothing in an email takes typing any more.
        // `where` is evaluated per element, so it reads `present` as the previous tag's passes left it.
        for (k, tag) in Pattern.elements.enumerated() where present.contains(k) {
            if k == Pattern.formGroup {
                // Only the TAGS: some mail wraps its whole content in one form, and cutting through the
                // closer showed it blank (2026-12-19). Submitting stays impossible without this pass: the
                // CSP's `form-action 'none'`, and `EmailWebView.decide` cancels every navigation that is
                // not a clicked link. The fields still go, on their own passes below.
                ran(h.removeOpeners(tag.opener))
                h.removeMatches(tag.closer)
                continue
            }
            ran(h.removePaired(opener: tag.opener, closer: tag.closer))   // `<tag ...> ... </tag>`
            ran(h.removeOpeners(tag.opener))                              // unmatched opener
        }
        if present.contains(Pattern.inputGroup) { ran(h.removeOpeners(Pattern.input)) }   // void: no closer
        // The two other ways a sender can make content editable: the attribute, matched only INSIDE a tag
        // so the word in an email's text survives, every occurrence in one tag; and CSS `user-modify`,
        // which inline styles (kept on purpose) could otherwise set.
        ran(h.removeContentEditable())
        ran(h.replace(Pattern.userModify, with: "x-removed$1"))
        if present.contains(Pattern.linkOrBaseGroup) { ran(h.removeOpeners(Pattern.linkOrBase)) }   // remote CSS, base href
        if present.contains(Pattern.metaGroup) { h.removeMetaRefresh() }                            // redirect
        h.breakEventHandlers()                                                                     // event handlers
        h.replace(Pattern.javascriptURL, with: "unsafe:")                                          // inert JS URLs
        // Last, and everywhere: what the attribute pass above cannot see. HTML also takes an attribute
        // straight after a quoted value (`<a href="x"contenteditable>`), after `/` (`<a/contenteditable>`),
        // and past a `>` inside a value (`<a title=">" contenteditable>`); each was live in WebKit. No
        // tag or quote tracking: every `contenteditable` left in the text becomes `content\u{2060}editable`,
        // which HTML reads as an unknown attribute. The word in an email's visible TEXT gets the same
        // invisible joiner (founder policy 2026-10-14: nothing in an email takes typing).
        h.breakWords(Pattern.contentEditableWord, at: 7)
        // The same for `shadowrootmode` (and the pre-standard `shadowroot`): a declarative shadow root
        // puts content where the view's read-only script cannot reach it, CLOSED where no script of ours
        // can (2026-11-02). `shadow\u{2060}rootmode` is an unknown attribute; the template stays inert.
        h.breakWords(Pattern.shadowRootWord, at: 6)
        return h.ns as String
    }

    // MARK: patterns (compiled once; `NSRegularExpression` matching is thread-safe)

    private enum Pattern {
        struct Element { let opener: NSRegularExpression; let closer: NSRegularExpression }

        /// `frameset` and `frame` since security review H1 (a `<frameset>` straight after `<body>` is
        /// honored). `frame` is a prefix of `frameset`, but every pattern ends in `\b`, so `<frame\b`
        /// never matches `<frameset`, and `frameset` is listed first.
        static let elementNames = ["script", "iframe", "frameset", "frame", "object", "embed", "form", "applet",
                                   "textarea", "select"]
        static let elements: [Element] = elementNames.map {
            Element(opener: re("(?i)<\($0)\\b"), closer: re("(?i)</\($0)\\s*>"))
        }
        static let formGroup = elementNames.firstIndex(of: "form")!
        static let input = re("(?i)<input\\b")
        /// Every tag token the passes look for, in one alternation with one capture group per pass, in this
        /// order: `elements` first (so element `k` is group `k + 1`), then the three below. A token starts
        /// with `<` and holds no other, so no match hides another, and a position matches at most one group:
        /// the one name that is a prefix of another (`frame`, of `frameset`) is cut off by the closing `\b`.
        static let anyTagNames = elementNames + ["input", "link|base", "meta"]
        static let anyTag = re("(?i)<(?:" + anyTagNames.map { "(\($0))" }.joined(separator: "|") + ")\\b")
        static let inputGroup = anyTagNames.firstIndex(of: "input")!
        static let linkOrBaseGroup = anyTagNames.firstIndex(of: "link|base")!
        static let metaGroup = anyTagNames.firstIndex(of: "meta")!
        static let linkOrBase = re("(?i)<(?:link|base)\\b")
        static let meta = re("(?i)<meta\\b")
        static let refresh = re("(?i)http-equiv\\s*=\\s*[\"']?refresh")
        /// Only a PREFILTER for `removeContentEditable`: a pass with no occurrence in its input changes nothing.
        static let contentEditable = re("(?i)\\scontenteditable")
        /// Every occurrence, anywhere. Its letters have no non-ASCII case variants (`Unit` tests), so a
        /// match is always the 15 ASCII characters and "content" is its first 7.
        static let contentEditableWord = re("(?i)contenteditable")
        /// Every occurrence, anywhere. Under `(?i)` its `s` also matches U+017F (long s), which is one
        /// UTF-16 unit like `s`, so "shadow" is always the first 6 units of a match.
        static let shadowRootWord = re("(?i)shadowroot")
        static let userModify = re("(?i)(?:-webkit-)?user-modify(\\s*:)")
        /// Only a PREFILTER for `breakEventHandlers`: an attribute name starts after one of these.
        static let eventHandler = re("(?i)[\\s/\"']on[a-z]")
        static let javascriptURL = re("(?i)javascript:")

        private static func re(_ pattern: String) -> NSRegularExpression {
            // swiftlint:disable:next force_try
            try! NSRegularExpression(pattern: pattern)   // literals, proved by every test that strips anything
        }
    }

    // MARK: the passes

    /// The HTML as UTF-16, the unit `NSRegularExpression` ranges count in, so token ranges index it directly.
    private struct Text {
        private(set) var ns: NSString

        init(_ s: String) { ns = NSString(string: s) }

        private var full: NSRange { NSRange(location: 0, length: ns.length) }

        private func units() -> [unichar] {
            var a = [unichar](repeating: 0, count: ns.length)
            a.withUnsafeMutableBufferPointer { ns.getCharacters($0.baseAddress!, range: full) }
            return a
        }

        private func ranges(_ re: NSRegularExpression) -> [NSRange] {
            re.matches(in: ns as String, range: full).map(\.range)
        }

        /// `ns` with `cuts` (ascending, disjoint) removed, each one NON-JOINING (`Unit.wouldJoin`); whether
        /// there were any.
        private mutating func remove(_ cuts: [Range<Int>], from u: [unichar]) -> Bool {
            guard !cuts.isEmpty else { return false }
            var out = [unichar]()
            out.reserveCapacity(u.count)
            var at = 0
            var gap = false
            func keep(_ part: ArraySlice<unichar>) {
                guard let first = part.first else { return }
                if gap, Unit.wouldJoin(out.last, first) { out.append(Unit.wordJoiner) }
                gap = false
                out.append(contentsOf: part)
            }
            for cut in cuts {
                keep(u[at..<cut.lowerBound])
                at = cut.upperBound
                gap = true
            }
            keep(u[at...])
            ns = NSString(characters: out, length: out.count)
            return true
        }

        @discardableResult
        mutating func replace(_ re: NSRegularExpression, with template: String) -> Bool {
            guard re.firstMatch(in: ns as String, range: full) != nil else { return false }
            ns = re.stringByReplacingMatches(in: ns as String, range: full, withTemplate: template) as NSString
            return true
        }

        /// A word joiner inserted `offset` units into every match of `re`.
        mutating func breakWords(_ re: NSRegularExpression, at offset: Int) {
            let found = ranges(re)
            guard !found.isEmpty else { return }
            let u = units()
            var out = [unichar]()
            out.reserveCapacity(u.count + found.count)
            var at = 0
            for r in found {
                out.append(contentsOf: u[at..<(r.location + offset)])
                out.append(Unit.wordJoiner)
                at = r.location + offset
            }
            out.append(contentsOf: u[at...])
            ns = NSString(characters: out, length: out.count)
        }

        /// Every event handler attribute (`onclick`) made an unknown one (`on\u{2060}click`), and nothing
        /// else: not a word in the email's text, where `<button onClick={save}>` quoted in a code review
        /// used to lose everything after `<button` (2026-12-19).
        ///
        /// Attribute names are found by HTML's own tag rules, so a `>` inside a quoted value does not end
        /// the tag, and a name may follow a quoted value or a `/` directly. Where a tag STARTS depends on
        /// what a small pass cannot know (a comment, a `<style>`, SVG), so every `<` plus a letter starts
        /// one, even inside another tag's value: each is one bit of `states`, and two tags in the same
        /// state are one bit, which is what keeps this linear. Reading too many tags costs nothing
        /// visible, because the name is broken by an invisible joiner and its value is never touched.
        mutating func breakEventHandlers() {
            guard Pattern.eventHandler.firstMatch(in: ns as String, range: full) != nil else { return }
            let u = units()
            var out = [unichar]()
            out.reserveCapacity(u.count + 64)
            var states: TagStates = []
            var breakAt = -1
            for (i, c) in u.enumerated() {
                if i == breakAt { out.append(Unit.wordJoiner) }
                if !states.isEmpty {
                    // A letter in either state starts an attribute name.
                    if !states.isDisjoint(with: [.gap, .afterName]), i + 2 < u.count, c | 0x20 == Unit.o, u[i + 1] | 0x20 == Unit.n, Unit.isASCIILetter(u[i + 2]) {
                        breakAt = i + 2
                    }
                    states = states.after(c)
                }
                if i > 0, u[i - 1] == Unit.lessThan, Unit.isASCIILetter(c) { states.insert(.tagName) }
                out.append(c)
            }
            ns = NSString(characters: out, length: out.count)
        }

        /// Every match of `re`, cut (non-joining).
        mutating func removeMatches(_ re: NSRegularExpression) {
            let found = ranges(re)
            guard !found.isEmpty else { return }
            _ = remove(found.map { $0.location..<NSMaxRange($0) }, from: units())
        }

        /// The passes whose tag appears, as indexes into `Pattern.anyTag`'s groups (minus one).
        func tagsPresent() -> IndexSet {
            var found = IndexSet()
            Pattern.anyTag.enumerateMatches(in: ns as String, range: full) { m, _, _ in
                guard let m else { return }
                for g in 1..<m.numberOfRanges where m.range(at: g).location != NSNotFound { found.insert(g - 1) }
            }
            return found
        }

        /// `<tag\b[^>]*>` (case-insensitive): an opener runs to the first `>` after its name. One with no
        /// `>` after it fails, and so does every later one, which is where the regex went quadratic.
        @discardableResult
        mutating func removeOpeners(_ opener: NSRegularExpression) -> Bool {
            let tokens = ranges(opener)
            guard !tokens.isEmpty else { return false }
            let u = units()
            var gt = NextGreaterThan(u)
            var cuts: [Range<Int>] = []
            var at = 0
            for t in tokens where t.location >= at {
                guard let g = gt.at(orAfter: NSMaxRange(t)) else { break }
                cuts.append(t.location..<(g + 1))
                at = g + 1
            }
            return remove(cuts, from: u)
        }

        /// `<tag\b[^>]*>.*?</tag\s*>` (case-insensitive, `.` spans lines): the opener, then everything up to
        /// the FIRST closer that starts after the opener's `>`. Closers start with `<` and hold no other
        /// `<`, so the regex's list of them is every place one could start, and openers taken left to right
        /// only ever need a LATER closer: one cursor over each list.
        @discardableResult
        mutating func removePaired(opener: NSRegularExpression, closer: NSRegularExpression) -> Bool {
            let tokens = ranges(opener)
            guard !tokens.isEmpty else { return false }
            let closers = ranges(closer)
            guard !closers.isEmpty else { return false }
            let u = units()
            var gt = NextGreaterThan(u)
            var c = 0
            var cuts: [Range<Int>] = []
            var at = 0
            for t in tokens where t.location >= at {
                guard let g = gt.at(orAfter: NSMaxRange(t)) else { break }
                while c < closers.count, closers[c].location <= g { c += 1 }
                guard c < closers.count else { break }   // no closer after this `>`, nor after any later one
                cuts.append(t.location..<NSMaxRange(closers[c]))
                at = NSMaxRange(closers[c])
            }
            return remove(cuts, from: u)
        }

        /// `<meta\b[^>]*http-equiv\s*=\s*["']?refresh[^>]*>`: the whole `<meta ...>` (to its first `>`) when
        /// a refresh declaration starts inside it. A declaration holds no `<` or `>`, so it can neither
        /// straddle the `<meta` nor run past the `>`. Declarations CAN overlap
        /// (`http-equiv=refreshttp-equiv=refresh`), and the regex's list then holds only the first; that
        /// changes no answer, since the one left out starts and ends later than the one kept, so whenever
        /// it lies inside a `<meta ...>` the kept one does too.
        @discardableResult
        mutating func removeMetaRefresh() -> Bool {
            let tokens = ranges(Pattern.meta)
            guard !tokens.isEmpty else { return false }
            let refreshes = ranges(Pattern.refresh)
            guard !refreshes.isEmpty else { return false }
            let u = units()
            var gt = NextGreaterThan(u)
            var r = 0
            var cuts: [Range<Int>] = []
            var at = 0
            for t in tokens where t.location >= at {
                guard let g = gt.at(orAfter: NSMaxRange(t)) else { break }
                while r < refreshes.count, refreshes[r].location < NSMaxRange(t) { r += 1 }
                guard r < refreshes.count else { break }
                guard refreshes[r].location < g else { continue }   // this `<meta>` declares no refresh
                cuts.append(t.location..<(g + 1))
                at = g + 1
            }
            return remove(cuts, from: u)
        }

        /// `(<[a-z][^>]*?)\scontenteditable(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+))?` (case-insensitive) → `$1`,
        /// repeated until nothing changes: every `contenteditable` attribute, with its value, inside a tag.
        ///
        /// One pass instead of a repeat (64 KB of attributes in one tag was 64 KB passes). The output is
        /// built left to right, and an attribute is cut the moment the OUTPUT ends with one inside an open
        /// tag, its value read from the input that follows. Checking the output rather than the input is
        /// what reproduces the repeat: a cut can join the text either side of it into a new attribute
        /// (`<a con contenteditabletenteditable`), which the repeat found on its next round.
        @discardableResult
        mutating func removeContentEditable() -> Bool {
            guard Pattern.contentEditable.firstMatch(in: ns as String, range: full) != nil else { return false }
            let u = units()
            var out = [unichar]()
            out.reserveCapacity(u.count)
            var cut = false
            var gap = false      // just after a cut: the next character may need a joiner first
            var tagStart: Int?   // in `out`: the first `<[a-z]` since the last `>`, if any
            var i = 0
            while i < u.count {
                let c = u[i]
                i += 1
                if gap {
                    gap = false
                    if Unit.wouldJoin(out.last, c) { out.append(Unit.wordJoiner) }
                }
                if c == Unit.greaterThan {
                    tagStart = nil
                } else if tagStart == nil, out.last == Unit.lessThan, Unit.isTagNameStart(c) {
                    tagStart = out.count - 1
                }
                out.append(c)
                guard c | 0x20 == Unit.e, let start = tagStart else { continue }
                let attr = out.count - Unit.contentEditable.count - 1   // where its `\s` would be
                guard attr >= start + 2, Unit.isSpace(out[attr]), Unit.endsWithContentEditable(out) else { continue }
                out.removeLast(Unit.contentEditable.count + 1)
                i = Unit.endOfAttributeValue(u, from: i)
                cut = true
                gap = true
            }
            guard cut else { return false }
            ns = NSString(characters: out, length: out.count)
            return true
        }
    }

    /// Where a reader could be inside a tag: the HTML standard's tokenizer states from the tag's name to
    /// its `>`, as a SET, one step per character.
    private struct TagStates: OptionSet {
        let rawValue: UInt8
        static let tagName = TagStates(rawValue: 1)
        /// Where an attribute name may start: after whitespace, `/` or a quoted value.
        static let gap = TagStates(rawValue: 2)
        static let name = TagStates(rawValue: 4)
        /// After a name and whitespace: an `=` still belongs to it, anything else starts another name.
        static let afterName = TagStates(rawValue: 8)
        static let beforeValue = TagStates(rawValue: 16)
        static let doubleQuoted = TagStates(rawValue: 32)
        static let singleQuoted = TagStates(rawValue: 64)
        static let unquoted = TagStates(rawValue: 128)

        func after(_ c: unichar) -> TagStates {
            var next: TagStates = []
            if contains(.doubleQuoted) { next.insert(c == Unit.doubleQuote ? .gap : .doubleQuoted) }
            if contains(.singleQuoted) { next.insert(c == Unit.singleQuote ? .gap : .singleQuoted) }
            guard c != Unit.greaterThan else { return next }   // ends every tag not inside quotes
            let space = Unit.isHTMLSpace(c)
            if contains(.tagName) { next.insert(space || c == Unit.slash ? .gap : .tagName) }
            if contains(.gap) { next.insert(space || c == Unit.slash ? .gap : .name) }
            if contains(.name) {
                next.insert(space ? .afterName : c == Unit.slash ? .gap : c == Unit.equals ? .beforeValue : .name)
            }
            if contains(.afterName) {
                next.insert(space ? .afterName : c == Unit.slash ? .gap : c == Unit.equals ? .beforeValue : .name)
            }
            if contains(.beforeValue) {
                next.insert(space ? .beforeValue : c == Unit.doubleQuote ? .doubleQuoted
                            : c == Unit.singleQuote ? .singleQuoted : .unquoted)
            }
            if contains(.unquoted) { next.insert(space ? .gap : .unquoted) }
            return next
        }
    }

    /// The position of the next `>` at or after a point, for points that only move forward.
    private struct NextGreaterThan {
        let u: [unichar]
        var at = 0
        init(_ u: [unichar]) { self.u = u }
        mutating func at(orAfter from: Int) -> Int? {
            if at < from { at = from }
            while at < u.count, u[at] != Unit.greaterThan { at += 1 }
            return at < u.count ? at : nil
        }
    }

    /// Hand-written character classes, each equal to ICU's under `(?i)` (`EmailSanitizerDifferentialTests`
    /// checks them against `NSRegularExpression` over every code point).
    enum Unit {
        static let lessThan: unichar = 0x3C
        static let greaterThan: unichar = 0x3E
        static let equals: unichar = 0x3D
        static let doubleQuote: unichar = 0x22
        static let singleQuote: unichar = 0x27
        static let slash: unichar = 0x2F
        static let e: unichar = 0x65
        static let n: unichar = 0x6E
        static let o: unichar = 0x6F

        static func isASCIILetter(_ c: unichar) -> Bool { (0x61...0x7A).contains(c | 0x20) && c < 0x80 }

        /// What HTML calls whitespace inside a tag, which is less than `\s`.
        static func isHTMLSpace(_ c: unichar) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0C || c == 0x0D }
        /// U+2060 WORD JOINER: invisible, zero width, not `\s`, not `\w`.
        static let wordJoiner: unichar = 0x2060

        /// Whether removing the text between `left` and `right` would JOIN them, so that a tag name, an
        /// attribute name or a word continues across the cut: `<inp` + `ut>` into `<input>`, `<` +
        /// `script>` into `<script>`, `<a ` + `contenteditable>` into an attribute AFTER the
        /// `contenteditable` pass ran, `"x"` + `onclick=` into an attribute after a quoted value. Such a
        /// cut leaves a word joiner instead, which keeps the two apart for every pattern here and for HTML
        /// (a tag or attribute name just carries it: `<inp\u{2060}ut>` is an unknown element,
        /// `\u{2060}contenteditable` an unknown attribute) while showing nothing.
        ///
        /// NOT a space: a space is itself an attribute boundary, so `<a<link>contenteditable>` would become
        /// `<a contenteditable>`. Before whitespace, `<` or `>`, after `>`, or at either end, the right side
        /// starts a new token anyway and nothing is added, so ordinary mail (a script between two tags, an
        /// attribute followed by a space) comes out as before.
        static func wouldJoin(_ left: unichar?, _ right: unichar) -> Bool {
            guard let left, left != greaterThan else { return false }
            return !isSpace(right) && right != lessThan && right != greaterThan
        }
        static let contentEditable = Array("contenteditable".utf16)

        /// `\s`: ICU's White_Space, all of it in the BMP.
        static func isSpace(_ c: unichar) -> Bool {
            switch c {
            case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
                return true
            default:
                return false
            }
        }

        /// `(?i)[a-z]`: ASCII letters, plus the two characters that case-fold onto them, long s (U+017F, to
        /// `s`) and the Kelvin sign (U+212A, to `k`).
        static func isTagNameStart(_ c: unichar) -> Bool {
            (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) || c == 0x17F || c == 0x212A
        }

        /// `(?i)contenteditable` at the end: none of its letters has a non-ASCII case variant, and it holds
        /// none of the pairs a ligature folds to (ff, fi, fl, st, ss).
        static func endsWithContentEditable(_ out: [unichar]) -> Bool {
            let n = contentEditable.count
            guard out.count >= n else { return false }
            let tail = out.count - n
            for k in 0..<n {
                let c = out[tail + k]
                guard c < 0x80, c | 0x20 == contentEditable[k] else { return false }
            }
            return true
        }

        /// `(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+))?` from `i`: where an attribute's optional value ends.
        static func endOfAttributeValue(_ u: [unichar], from i: Int) -> Int {
            var k = i
            while k < u.count, isSpace(u[k]) { k += 1 }
            guard k < u.count, u[k] == equals else { return i }
            k += 1
            while k < u.count, isSpace(u[k]) { k += 1 }
            guard k < u.count, u[k] != greaterThan else { return i }
            let q = u[k]
            // Linear overall: a quote that closes moves the caller's `i` past everything scanned; one that
            // never closes means no later `q` exists at all, so no later value can start with one and
            // scan again. At most one failed scan per quote character per pass.
            if q == doubleQuote || q == singleQuote, let close = u[(k + 1)...].firstIndex(of: q) {
                return close + 1
            }
            var e = k   // unquoted, or a quote never closed: `[^\s>]+`
            while e < u.count, !isSpace(u[e]), u[e] != greaterThan { e += 1 }
            return e
        }
    }
}

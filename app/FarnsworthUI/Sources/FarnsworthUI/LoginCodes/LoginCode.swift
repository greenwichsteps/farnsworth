import Foundation

/// Sign-in codes and sign-in links in new mail (GRE-571, `app/gre-571-login-codes-design.md`): the one
/// rule every surface asks. Pure, so the whole corpus is testable without a store or a view.
public enum LoginCode {
    struct Offer: Equatable, Sendable {
        let code: String?
        let link: URL?
    }

    /// What detection needs to know about a message besides its words.
    public struct Context: Equatable, Sendable {
        let subject: String
        /// Gmail's snippet, entity-decoded. Asked after the subject and before the body, so the row (which
        /// has only these two) and the open message agree whenever the snippet's answer is clear (M4).
        let snippet: String
        let senderAddress: String
        let receivedAt: Date
        let labels: Set<String>

        public init(subject: String, snippet: String = "", senderAddress: String, receivedAt: Date, labels: Set<String>) {
            self.subject = subject
            self.snippet = snippet
            self.senderAddress = senderAddress
            self.receivedAt = receivedAt
            self.labels = labels
        }
    }

    /// A body's words and links, read once where the message is built or filled in (GRE-571), so a
    /// render never parses HTML.
    public struct BodyWords: Equatable, Sendable {
        let text: String
        let links: [Link]

        init(text: String, links: [Link]) {
            self.text = text
            self.links = links
        }

        init(_ body: RenderBody) {
            let (text, links) = LoginCode.textAndLinks(from: body)
            self.init(text: text, links: links)
        }
    }

    struct Link: Equatable, Sendable {
        let text: String
        let url: URL
    }

    /// How long after arrival a code or link is offered (founder, 2026-11-06).
    static let window: TimeInterval = 15 * 60
    /// Clock skew allowed for a message dated slightly after `now`.
    static let skew: TimeInterval = 60

    static func expires(_ context: Context) -> Date { context.receivedAt.addingTimeInterval(window) }

    /// Whether this message may offer anything at `now`: inside the window and in none of the excluded
    /// labels. The one owner of that question, asked by `detect` and by whoever decides whether a body is
    /// worth parsing at all (I2), so the two cannot disagree.
    static func mayOffer(_ context: Context, now: Date) -> Bool {
        let age = now.timeIntervalSince(context.receivedAt)
        guard age < window, age >= -skew else { return false }
        return context.labels.isDisjoint(with: ["SPAM", "TRASH", "SENT", "DRAFT"])
    }

    /// `text` is the body's words, or empty where only the subject and snippet are known (a row, a
    /// notification). The code is the subject's answer, else the snippet's, else the body's: one order
    /// for every surface, so the row and the open message agree when the snippet is clear (M4).
    static func detect(context: Context, text: String, links: [Link], now: Date) -> Offer? {
        guard mayOffer(context, now: now) else { return nil }
        let code = bestCode(in: context.subject) ?? bestCode(in: context.snippet) ?? bestCode(in: text)
        let link = links.first { qualifies($0, sender: context.senderAddress) }?.url
        guard code != nil || link != nil else { return nil }
        return Offer(code: code, link: link)
    }

    // MARK: codes

    private static let wording: Set<String> = [
        "code", "codes", "verification", "verify", "one-time", "otp", "passcode", "sign-in", "login",
        "log-in", "2fa", "two-factor", "authentication", "signin",
    ]
    /// Two-word wording, matched on consecutive tokens.
    private static let wordingPairs: Set<String> = ["sign in", "log in", "signing in", "logging in", "security code"]
    /// A token right after one of these (within two tokens) is a number of something else.
    private static let rejectBefore: Set<String> = [
        "order", "no", "number", "reservation", "confirmation", "invoice", "ticket", "booking", "ending",
        "ref", "reference", "tracking", "account", "case", "id",
    ]
    /// A token within three tokens after one of these is a number to ring: "call us on 48291" (M6).
    private static let rejectAfterPhone: Set<String> = ["call", "phone", "tel"]
    /// A sentence holding one of these is about a voucher, not a sign-in.
    private static let voucher = ["gift card", "promo", "discount", "coupon", "voucher"]
    /// "confirmation code" is a sign-in code (Slack's, founder 2026-11-09) unless the same sentence is
    /// about a purchase or a trip: then it is a booking reference, and the sentence offers nothing.
    private static let purchase = ["order", "booking", "reservation", "invoice", "ticket", "flight", "itinerary",
                                   "purchase", "shipment", "receipt", "payment"]
    /// A code in two halves of letters only ("VGK-JLS", Slack's shape): a code only right beside the
    /// wording, since "USA-UK" or "NEW-YORK" are words too.
    private static let lettersOnlyReach = 3

    private struct Token { let text: String; let range: Range<String.Index> }

    private static let tokenPattern = try! NSRegularExpression(pattern: "[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*")

    private static func tokens(_ s: String) -> [Token] {
        let ns = s as NSString
        return tokenPattern.matches(in: s, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            Range(m.range, in: s).map { Token(text: String(s[$0]), range: $0) }
        }
    }

    /// Rule change forced by `testTwoEquallyCloseCodesOfferNothing` ("Your code is 482913 or code
    /// 771204"): the two codes sit 2 and 1 tokens from their own "code", so exact-distance ties never
    /// fired. A rival within this many tokens of the best now makes the answer nil.
    private static let ambiguityMargin = 1

    /// The code in one piece of text: the candidate nearest sign-in wording. Nil when there is none, or
    /// when a DIFFERENT candidate is nearly as near (a wrong code is worse than none).
    private static func bestCode(in text: String) -> String? {
        let found = candidates(in: text)
        guard let best = found.min(by: { $0.distance < $1.distance }) else { return nil }
        let rival = found.contains { $0.code != best.code && $0.distance <= best.distance + ambiguityMargin }
        return rival ? nil : best.code
    }

    /// Every candidate near sign-in wording, ambiguity or not. For hiding codes (Spotlight, GRE-594),
    /// where two near candidates mean hide both, not offer neither.
    static func codes(in text: String) -> Set<String> {
        Set(candidates(in: text).map(\.code))
    }

    private static func candidates(in text: String) -> [(code: String, distance: Int)] {
        var found: [(code: String, distance: Int)] = []
        for sentence in sentences(text) {
            let lower = sentence.lowercased()
            if voucher.contains(where: { lower.contains($0) }) { continue }
            if lower.contains("confirmation"), purchase.contains(where: { lower.contains($0) }) { continue }
            let toks = tokens(sentence)
            let words = toks.map { $0.text.lowercased() }
            var anchors: [Int] = []
            for (i, w) in words.enumerated() {
                if wording.contains(w) { anchors.append(i) }
                if i + 1 < words.count, wordingPairs.contains(w + " " + words[i + 1]) { anchors.append(i) }
            }
            guard !anchors.isEmpty else { continue }
            for (i, tok) in toks.enumerated() where isCandidate(tok, at: i, in: toks, words: words, sentence: sentence) {
                let distance = anchors.map { abs($0 - i) }.min()!
                let reach = tok.text.contains(where: \.isNumber) ? 8 : lettersOnlyReach
                if distance <= reach { found.append((tok.text, distance)) }
            }
        }
        return found
    }

    private static func sentences(_ text: String) -> [String] {
        // A full stop ends a sentence only before a space, so "G-482913." and "10.30" stay whole.
        text.replacingOccurrences(of: ". ", with: ".\n").replacingOccurrences(of: "! ", with: "!\n")
            .replacingOccurrences(of: "? ", with: "?\n")
            .split(whereSeparator: \.isNewline).map(String.init)
    }

    private static func isCandidate(_ tok: Token, at i: Int, in toks: [Token], words: [String], sentence: String) -> Bool {
        let bare = tok.text.replacingOccurrences(of: "-", with: "")
        let twoHalvesOfLetters = tok.text.range(of: #"^[A-Z]{2,4}-[A-Z]{2,4}$"#, options: .regularExpression) != nil
        guard (4...8).contains(bare.count), bare.contains(where: \.isNumber) || twoHalvesOfLetters,
              tok.text.filter({ $0 == "-" }).count <= 1 else { return false }
        // Letters, if any, are capitals: "ABC123", "G-482913"; a word like "2nd" or "abc123" is not a code.
        guard bare.allSatisfy({ $0.isNumber || ($0.isLetter && $0.isUppercase && $0.isASCII) }) else { return false }
        // A year.
        if bare.count == 4, bare.allSatisfy(\.isNumber), let n = Int(bare), (1900...2099).contains(n) { return false }
        // Glued to something: "#1234", "$123", "_XY7ZK2", "10:30", "203.0", "415-555-0147", "4417 2290 8813".
        let before = tok.range.lowerBound > sentence.startIndex ? sentence[sentence.index(before: tok.range.lowerBound)] : " "
        let after = tok.range.upperBound < sentence.endIndex ? sentence[tok.range.upperBound] : " "
        if "#$€£_/:@.+-".contains(before) || "%_/:@-".contains(after) { return false }
        if after == "." || after == ",", sentence[tok.range.upperBound...].dropFirst().first?.isNumber == true { return false }
        if before == " ", i > 0, toks[i - 1].text.allSatisfy(\.isNumber), toks[i - 1].range.upperBound == sentence.index(before: tok.range.lowerBound) { return false }
        if after == " ", i + 1 < toks.count, toks[i + 1].text.allSatisfy(\.isNumber),
           toks[i + 1].range.lowerBound == sentence.index(after: tok.range.upperBound) { return false }
        // A local phone number: "555-0147" (M6).
        if tok.text.range(of: #"^[0-9]{3}-[0-9]{4}$"#, options: .regularExpression) != nil { return false }
        // Named as something else: "order 448812", "account ending 0000", "Reference: order 771204".
        for back in 1...2 where i - back >= 0 {
            let word = words[i - back]
            // "confirmation code: 9VG-JLS" names a sign-in code; a purchase or a trip in the sentence was
            // already ruled out in `bestCode`.
            if word == "confirmation", i - back + 1 < words.count, ["code", "codes"].contains(words[i - back + 1]) { continue }
            if rejectBefore.contains(word) { return false }
        }
        // A number to ring: "call 555-0147", "phone us on 5550147" (M6).
        for back in 1...3 where i - back >= 0 {
            if rejectAfterPhone.contains(words[i - back]) { return false }
        }
        // Money: "USD 20".
        if i > 0, ["usd", "eur", "gbp", "cad", "aud"].contains(words[i - 1]) { return false }
        return true
    }

    // MARK: links

    private static let redirectNames: Set<String> = [
        "url", "uri", "next", "redirect", "redirect_uri", "redirect_url", "return", "return_to", "returnto",
        "dest", "destination", "target", "goto", "continue", "r", "u",
    ]

    /// Schemes refused at the start of a value (F3). A list, not any `name:`, so a token holding a colon
    /// mid-value ("t=ab:cd") stays allowed; the generic `name:/` rule below still catches other schemes
    /// written with a slash.
    private static let valueStartScheme =
        #"(^|[=&/?#])(javascript|vbscript|data|file|blob|filesystem|about|intent|view-source|ws|wss|ftp|http|https):"#

    /// An open redirect in the query OR the fragment: both get exactly the same check, since a page's own
    /// script can redirect using its fragment ("#/login?next=..."), so neither part is exempt.
    private static func redirects(_ url: URL) -> Bool {
        [url.query, url.fragment].contains { part in part.map(unsafeURLPart) ?? false }
    }

    /// One query or fragment, percent-decoded until it stops changing (at most 3 times). Fails closed:
    /// a malformed escape, a "%" left over, any control or whitespace character, "//" (once a backslash
    /// reads as "/"), a scheme marker, or a parameter named like a destination refuses the link.
    private static func unsafeURLPart(_ raw: String) -> Bool {
        if raw.isEmpty { return false }
        var q = raw
        for _ in 0..<3 {
            // A malformed escape ("%", "%zz") cannot be decoded, so the part cannot be checked: refuse.
            guard let d = q.removingPercentEncoding else { return true }
            if d == q { break }
            q = d
        }
        // Still holding "%" after the passes: over-encoded, so not checkable.
        if q.contains("%") { return true }
        // Browsers strip some of these ("/\t/evil" can become "//evil"), so none is allowed (F1).
        let refused = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
        if q.unicodeScalars.contains(where: refused.contains) { return true }
        q = q.lowercased().replacingOccurrences(of: "\\", with: "/")
        if q.contains("//") { return true }
        // A scheme marker: "scheme:/" anywhere, a bare "http:" / "https:" ("https:evil.example"), or a
        // listed scheme at the start of a value ("x=javascript:alert(1)", "x=data:text/html,hi").
        if q.range(of: #"[a-z][a-z0-9+.-]*:/"#, options: .regularExpression) != nil
            || q.contains("http:") || q.contains("https:")
            || q.range(of: valueStartScheme, options: .regularExpression) != nil { return true }
        // Parameter names, only where the part holds key=value pairs ("#section-2" has none).
        guard q.contains("=") else { return false }
        return q.split(whereSeparator: { "&?;#".contains($0) }).contains { pair in
            let name = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[0]
            return redirectNames.contains(String(name))
        }
    }

    /// Phrases, not bare "continue" or "confirm": "Continue shopping" is not a sign-in link.
    private static let linkWording = ["sign in", "sign-in", "signin", "log in", "login", "log-in", "verify",
                                      "magic", "checkpoint", "continue to sign in", "continue to log in",
                                      "confirm your email", "confirm your sign", "confirm sign", "confirm login"]

    /// The host as the bar SHOWS it (security ruling H): the ASCII form, punycode for an international
    /// name ("xn--pple-43d.com", never a Cyrillic look-alike of apple.com) and percent escapes left as
    /// escapes, with any control or format scalar (Cc, Cf: U+202E and the like) removed. What the user
    /// reads is then what Open will visit, letter for letter.
    static func displayHost(_ url: URL) -> String? {
        dnsHost(url).map(displayable)
    }

    /// The URL's host as a DNS name, or nil when it is not one (security ruling H). The rules have one
    /// owner, `ShownHost` (shared with GRE-574's Unsubscribe alert): taken without percent-decoding,
    /// non-ASCII labels as xn-- punycode, lowercased, every label letters, digits and inner hyphens, at
    /// least one dot, at most 253 characters, no numeric host, and refused, never stripped, when it holds
    /// a hidden scalar, a "%", a trailing dot or user info. So the host shown and the host Open visits
    /// are always the same string.
    static func dnsHost(_ url: URL) -> String? {
        ShownHost.of(url)
    }

    /// `dnsHost` for a bare domain (the sender's), through the same owner.
    static func dnsName(domain: String) -> String? {
        ShownHost.of(domain: domain)
    }

    /// `text` without control or format scalars (Cc, Cf), for anything shown beside a link.
    static func displayable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
        }))
    }

    /// Fails closed: the link's host must be the sender's own domain or a subdomain of it. Registrable-domain
    /// equality is NOT the rule, since shared-hosting suffixes (`herokuapp.com`) would let one tenant pass
    /// for another. Cost, accepted: a sender on a mail subdomain gets no Open for a link on its parent.
    private static func qualifies(_ link: Link, sender: String) -> Bool {
        let url = link.url
        // https only (GRE-587): a plain http sign-in link can be altered on the way.
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil,
              let h = dnsHost(url),
              let at = sender.lastIndex(of: "@"),
              let d = dnsName(domain: String(sender[sender.index(after: at)...])) else { return false }
        guard registrableDomain(h) != nil, registrableDomain(d) != nil,
              h == d || h.hasSuffix("." + d) else { return false }
        if redirects(url) { return false }
        let words = (link.text + " " + url.path).lowercased()
        return linkWording.contains { words.contains($0) }
    }

    /// Two-part public suffixes in common use; a suffix not listed is read as one label.
    ///
    /// The second half is shared hosting (GRE-587): anyone can publish under these, and the From
    /// domain is not authenticated, so a spoofed `x@vercel.app` must not make `attacker.vercel.app`
    /// the sender's own. As suffixes, a bare `vercel.app` sender has no registrable domain at all,
    /// and each tenant (`victim.vercel.app`) is its own site.
    private static let twoPartSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "com.au", "net.au", "org.au", "co.nz", "co.jp",
        "ne.jp", "co.kr", "co.in", "com.br", "com.cn", "com.tw", "com.hk", "com.sg", "com.mx", "co.za",
        "com.tr", "com.ar",
        "vercel.app", "github.io", "gitlab.io", "netlify.app", "pages.dev", "workers.dev", "herokuapp.com",
        "web.app", "firebaseapp.com", "appspot.com", "azurewebsites.net", "cloudfront.net", "blogspot.com",
        "wordpress.com", "glitch.me", "onrender.com", "fly.dev", "repl.co", "replit.app", "ngrok.io",
        "ngrok-free.app", "surge.sh", "myshopify.com", "wixsite.com", "squarespace.com", "webflow.io",
        "framer.app", "carrd.co", "notion.site", "translate.goog", "bitbucket.io", "deno.dev", "run.app",
        "amplifyapp.com", "railway.app", "streamlit.app", "pythonanywhere.com",
    ]

    static func registrableDomain(_ host: String) -> String? {
        var h = host.lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        let labels = h.split(separator: ".").map(String.init)
        guard labels.count >= 2 else { return nil }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        if twoPartSuffixes.contains(lastTwo) {
            guard labels.count >= 3 else { return nil }
            return labels.suffix(3).joined(separator: ".")
        }
        return lastTwo
    }

    // MARK: a message body

    /// The words and the links of a loaded body. Detection only: nothing here is shown.
    static func textAndLinks(from body: RenderBody) -> (text: String, links: [Link]) {
        switch body {
        case .plain(let visible, _):
            return (visible, [])
        case .html(let html):
            return (HTMLEntities.decode(PlainText.from(html: scanned(html))), links(inHTML: html))
        default:
            return ("", [])
        }
    }

    private static let maxHTMLUnits = 262_144
    private static let maxAnchors = 200
    /// Bounded on every part, so hostile HTML (thousands of unclosed anchors) cannot go quadratic.
    private static let anchorPattern = try! NSRegularExpression(
        pattern: #"<a\s[^>]{0,2000}?href\s*=\s*(?:"([^"]{0,2048})"|'([^']{0,2048})')[^>]{0,2000}>((?:(?!</?a[\s>]).){0,500}?)</a\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])

    /// The first `maxHTMLUnits` of `html`, the same part the anchor scan reads, cut on a whole character
    /// so a surrogate pair is never split (I2).
    private static func scanned(_ html: String) -> String {
        let ns = html as NSString
        guard ns.length > maxHTMLUnits else { return html }
        return ns.substring(with: ns.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: maxHTMLUnits)))
    }

    private static func links(inHTML html: String) -> [Link] {
        let ns = html as NSString
        let scan = NSRange(location: 0, length: min(ns.length, maxHTMLUnits))
        var out: [Link] = []
        anchorPattern.enumerateMatches(in: html, range: scan) { m, _, stop in
            guard let m else { return }
            let hrefRange = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
            let href = HTMLEntities.decode(ns.substring(with: hrefRange)).trimmingCharacters(in: .whitespaces)
            if let url = URL(string: href) {
                let text = HTMLEntities.decode(PlainText.from(html: ns.substring(with: m.range(at: 3))))
                    .replacingOccurrences(of: "\u{00A0}", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                out.append(Link(text: text, url: url))
            }
            if out.count >= maxAnchors { stop.pointee = true }
        }
        return out
    }
}

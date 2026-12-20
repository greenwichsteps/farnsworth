import XCTest
@testable import FarnsworthUI

/// GRE-571: the one rule for sign-in codes and links. Fixtures are shaped like real sign-in emails,
/// with every code, number, name and address invented.
final class LoginCodeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func ctx(_ subject: String, from sender: String = "no-reply@example.com",
                     age: TimeInterval = 60, labels: Set<String> = ["INBOX"]) -> LoginCode.Context {
        LoginCode.Context(subject: subject, senderAddress: sender, receivedAt: now.addingTimeInterval(-age), labels: labels)
    }

    private func code(_ subject: String, _ text: String, from sender: String = "no-reply@example.com") -> String? {
        LoginCode.detect(context: ctx(subject, from: sender), text: text, links: [], now: now)?.code
    }

    // MARK: the corpus

    /// Every one of these is a real kind of sign-in email: each must give its code.
    func testEveryCodeEmailGivesItsCode() {
        let cases: [(subject: String, text: String, code: String)] = [
            ("Your temporary ChatGPT login code", "Enter this temporary verification code to continue: 418273 If you were not trying to log in, ignore this.", "418273"),
            ("Your login code is 552019", "Use the code below to sign in to your account: 552019 This code expires in 15 minutes.", "552019"),
            ("Example Account Verification Code", "Hi, Your Example account verification code is: 730164 This code will expire in 10 minutes.", "730164"),
            ("381920 verification code to complete your sign in", "Enter your one-time verification code to sign in.", "381920"),
            ("204817 is your verification code", "We Received A Request to Reset Your Password. Please use this code to reset your password. 204817", "204817"),
            ("660413 is your verification code", "Your verification code. Enter the following verification code when prompted: 660413", "660413"),
            ("Your Example verification code", "Hi Dana, Enter this code in Example to verify your email: 9032", "9032"),
            ("Your Email Verification Code", "One last step! Your email verification code is: 4518 Please copy the above code and paste it into the app.", "4518"),
            ("Your sign-in code", "Your security code is G-482913. Don't share it with anyone.", "G-482913"),
            ("Two-factor authentication", "Your 2FA code: ABC123", "ABC123"),
            // Slack: "confirmation code", and a code in two halves (founder: both count).
            ("Slack confirmation code: 9VG-JLS", "Confirm your email address. Here's your confirmation code. You can copy it into the open browser window.", "9VG-JLS"),
            ("Slack confirmation code: VGK-JLS", "Confirm your email address. Here's your confirmation code.", "VGK-JLS"),
            ("Confirm your email", "Your confirmation code is 527381. It expires in 10 minutes.", "527381"),
        ]
        var missed: [String] = []
        for c in cases where code(c.subject, c.text) != c.code { missed.append(c.subject) }
        XCTAssertEqual(missed, [], "\(missed.count) of \(cases.count) code emails gave the wrong answer")
    }

    /// Every one of these looks a little like a code email: none may give anything.
    func testNoLookAlikeGivesACode() {
        let cases: [(subject: String, text: String)] = [
            ("Order #1234 confirmed", "Order #1234 Thank you for your order! We're getting your order ready to be shipped."),
            ("Automatic Payment Confirmation B1234567890_XY7ZK2", "Thank you for your payment! Your payment of $123.45 for 2400 EXAMPLE is complete."),
            ("Reservation Confirmation: DANA, your reservation #12345678US1", "YOUR RESERVATION IS CONFIRMED Reservation #12345678US1 Pick up 10:30 AM"),
            ("Resend Your Gift Card Code", "Need help locating your Gift Card Code? Your gift card code is 4417 2290 8813."),
            ("Don't write code until someone actually asks for it", "Why one company created and sold its product by hand three times before building anything. 2026 edition."),
            ("Your order number is 448812", "Thanks! Your order number is 448812 and ships in 2 days."),
            ("New Zoom Sign-in Detected", "We noticed a new sign-in to your account at 10:42 PM from 203.0.113.7."),
            ("Your sign-in phone number has been added", "You've successfully added +1 415-555-0147 as your sign-in phone number."),
            ("Invoice 2025-1187", "Your verification of invoice 77812 is complete. Amount due USD 20.00."),
            ("Account update", "Your login was successful. Account ending 0000."),
            // "confirmation code" counts only away from orders and bookings (founder, 2026-11-09).
            ("Booking confirmation code: ABC123", "Your booking confirmation code is ABC123. See you on Friday."),
            ("Order confirmed", "Your order confirmation code is 448812 and it ships in 2 days."),
            ("Your reservation is confirmed", "Reservation confirmation code: XK7Q42. Check-in from 3 PM."),
            ("Flight itinerary", "Your flight confirmation code is QX-7RT2."),
            // A two-half code needs sign-in wording near it, and two halves of letters alone stay narrow.
            ("Team update", "The USA-UK call moved to Friday."),
            ("Your code", "Your code expires soon, so visit the NEW-YORK office today."),
        ]
        var wrong: [String] = []
        for c in cases where code(c.subject, c.text) != nil { wrong.append(c.subject) }
        XCTAssertEqual(wrong, [], "\(wrong.count) of \(cases.count) look-alikes offered a code")
    }

    // MARK: Review Focus

    func testZoomStyleCodeOnlyInTheBody() {
        let snippet = "Zoom Logo Hi Dana, We detected an unusual sign-in from a device or location you don't usually use. If"
        XCTAssertNil(code("Code for signing in to Zoom", snippet), "the snippet holds no code")
        XCTAssertEqual(code("Code for signing in to Zoom", snippet + " this was you, enter the code below to sign in: 993104"), "993104")
    }

    func testTwoEquallyCloseCodesOfferNothing() {
        XCTAssertNil(code("Sign in", "Your code is 482913 or code 771204"))
        XCTAssertEqual(code("Sign in", "Your code is 482913. Reference: order 771204"), "482913", "a different sentence with no sign-in wording is never a rival")
    }

    func testWindowEdges() {
        let text = "Your verification code is 552019"
        func at(_ age: TimeInterval) -> String? {
            LoginCode.detect(context: ctx("Sign in", age: age), text: text, links: [], now: now)?.code
        }
        XCTAssertEqual(at(14 * 60), "552019")
        XCTAssertNil(at(16 * 60), "older than 15 minutes")
        XCTAssertNil(at(-5 * 60), "a date in the future is not trusted")
        XCTAssertEqual(at(-30), "552019", "half a minute of clock skew is allowed")
        XCTAssertEqual(LoginCode.expires(ctx("x", age: 60)), now.addingTimeInterval(-60 + 15 * 60))
    }

    func testExcludedLabels() {
        for label in ["SPAM", "TRASH", "SENT", "DRAFT"] {
            let offer = LoginCode.detect(context: ctx("Sign in", labels: ["INBOX", label]),
                                         text: "Your verification code is 552019", links: [], now: now)
            XCTAssertNil(offer, "\(label) mail must offer nothing")
        }
    }

    func testLinkDomainRule() {
        func link(_ url: String, text: String = "Sign in", from sender: String = "security-noreply@linkedin.com") -> URL? {
            LoginCode.detect(context: ctx("Verify your new device", from: sender), text: "",
                             links: [LoginCode.Link(text: text, url: URL(string: url)!)], now: now)?.link
        }
        XCTAssertNotNil(link("https://www.linkedin.com/checkpoint/verify?t=1"), "the sender's own domain")
        XCTAssertNotNil(link("https://linkedin.com/login/confirm"), "the bare domain")
        XCTAssertNil(link("https://u123.ct.sendgrid.net/ls/click?upn=abc"), "a tracking domain is not the sender's")
        XCTAssertNil(link("https://linkedin.com.evil.example/login"), "a lookalike suffix")
        XCTAssertNil(link("https://user@linkedin.com/login"), "credentials in the URL")
        XCTAssertNil(link("https://www.linkedin.com:8443/login"), "an unusual port")
        XCTAssertNil(link("javascript:alert(1)"), "not http(s)")
        XCTAssertNil(link("https://www.linkedin.com/feed", text: "Read more"), "not sign-in wording")
        XCTAssertNotNil(link("https://www.linkedin.com/checkpoint/verify", text: "Continue"), "wording in the path is enough")
        XCTAssertNil(link("https://accounts.example.co.uk/sign-in", from: "noreply@mail.example.co.uk"), "a sibling subdomain is not the sender's own host")
        XCTAssertNotNil(link("https://www.example.co.uk/sign-in", from: "noreply@example.co.uk"), "a two-part suffix")
        XCTAssertNil(link("https://attacker.herokuapp.com/login", from: "noreply@victim.herokuapp.com"), "a shared-hosting tenant")
        // GRE-587: the From domain is not authenticated, so shared hosting cannot vouch for a link.
        XCTAssertNil(link("https://attacker.vercel.app/login", from: "x@vercel.app"), "a spoofed shared-hosting sender")
        XCTAssertNil(link("https://evil.github.io/sign-in", from: "noreply@github.io"), "a spoofed shared-hosting sender")
        XCTAssertNotNil(link("https://app.victim.vercel.app/login", from: "x@victim.vercel.app"), "a tenant's own subdomain")
        XCTAssertNil(link("http://www.linkedin.com/checkpoint/verify"), "plain http")
        XCTAssertNil(link("https://www.linkedin.com/redir?url=https%3A%2F%2Fevil.example"), "an open redirect, encoded")
        XCTAssertNil(link("https://www.linkedin.com/login?next=http://evil.example"), "an open redirect, plain")
        XCTAssertNil(link("https://www.linkedin.com/login?x=https%253A%252F%252Fevil.example"), "double-encoded redirect")
        XCTAssertNil(link("https://www.linkedin.com/login?u=//evil.example"), "protocol-relative redirect")
        XCTAssertNil(link("https://www.linkedin.com/login?next=/feed"), "a destination parameter by name")
        XCTAssertNil(link("https://www.linkedin.com/login?x=%&y=https%253A%252F%252Fevil.example"), "a malformed escape fails closed")
        XCTAssertNil(link("https://www.linkedin.com/login?x=%zz&y=abc"), "a malformed escape fails closed, alone")
        XCTAssertNil(link("https://www.linkedin.com/login?x=/\\evil.example"), "slash then backslash")
        XCTAssertNil(link("https://www.linkedin.com/login?x=https:\\\\evil.example"), "backslashes after a scheme")
        XCTAssertNil(link("https://www.linkedin.com/login?x=https:evil.example"), "a scheme with no slashes")
        XCTAssertNil(link("https://www.linkedin.com/login?x=https%25253A%25252F%25252Fevil.example"), "triple-encoded")
        XCTAssertNotNil(link("https://www.linkedin.com/login?token=abc123&email=a%40b.com"), "tokens stay allowed")
        // Fix round 4. Each fixture has sign-in wording, https, the sender's own host and no port or
        // credentials, so only the rule named refuses it. URL(string:) keeps these as written: the query
        // and fragment below reach the check exactly as typed (verified: "%09" and "%00" stay escaped
        // and decode to a tab and a NUL; "#/redirect?url=https://..." is the whole fragment).
        XCTAssertNil(link("https://www.linkedin.com/login?x=/%09/evil.example"), "F1: a tab browsers would strip (\"/\\t/\" reads \"//\")")
        XCTAssertNil(link("https://www.linkedin.com/login?x=%00"), "F1: a NUL after decoding")
        XCTAssertNil(link("https://www.linkedin.com/login#/redirect?url=https://evil.example"), "F2: a destination in the fragment")
        XCTAssertNil(link("https://www.linkedin.com/login#//evil.example"), "F2: a protocol-relative fragment")
        XCTAssertNil(link("https://www.linkedin.com/login#/login?next=/feed"), "F2: a destination name in the fragment (no \"//\", no scheme)")
        XCTAssertNil(link("https://www.linkedin.com/login?x=javascript:alert(1)"), "F3: javascript: at a value's start")
        XCTAssertNil(link("https://www.linkedin.com/login?x=data:text/html,hi"), "F3: data: at a value's start")
        XCTAssertNotNil(link("https://www.linkedin.com/login#section-2"), "F2: a plain anchor stays allowed")
        XCTAssertNotNil(link("https://www.linkedin.com/login?t=ab:cd"), "F3: a colon inside a token stays allowed")
        XCTAssertNil(link("https://www.linkedin.com/shop", text: "Continue shopping"), "bare continue is not sign-in wording")
        XCTAssertNotNil(link("https://www.linkedin.com/shop", text: "Continue to sign in"), "a sign-in phrase")
        XCTAssertNil(link("https://other.co.uk/sign-in", from: "noreply@example.co.uk"), "co.uk is not one site")
    }

    func testRegistrableDomain() {
        XCTAssertEqual(LoginCode.registrableDomain("www.linkedin.com"), "linkedin.com")
        XCTAssertEqual(LoginCode.registrableDomain("a.b.example.co.uk"), "example.co.uk")
        XCTAssertEqual(LoginCode.registrableDomain("LINKEDIN.COM."), "linkedin.com")
        XCTAssertNil(LoginCode.registrableDomain("localhost"))
        XCTAssertNil(LoginCode.registrableDomain("co.uk"))
    }

    func testABodyGivesItsTextAndLinks() {
        let html = #"<p>Your code: <b>552019</b></p><a href="https://www.linkedin.com/checkpoint/verify?a=1&amp;b=2">Sign&nbsp;in</a><a href='mailto:x@y.z'>mail</a>"#
        let (text, links) = LoginCode.textAndLinks(from: .html(html))
        XCTAssertTrue(text.contains("552019"))
        XCTAssertEqual(links.map(\.url.absoluteString), ["https://www.linkedin.com/checkpoint/verify?a=1&b=2", "mailto:x@y.z"])
        XCTAssertEqual(links.first?.text, "Sign in")
        XCTAssertEqual(LoginCode.textAndLinks(from: .plain(visible: "code 1234", quoted: nil)).text, "code 1234")
        XCTAssertEqual(LoginCode.textAndLinks(from: .loading).links, [])
    }

    func testACodeAndALinkTogether() {
        let offer = LoginCode.detect(context: ctx("Sign in to Example", from: "no-reply@example.com"),
                                     text: "Your sign-in code is 552019, or use the link below.",
                                     links: [LoginCode.Link(text: "Sign in", url: URL(string: "https://example.com/login")!)],
                                     now: now)
        XCTAssertEqual(offer?.code, "552019")
        XCTAssertEqual(offer?.link?.host, "example.com")
    }

    // MARK: fix round 1

    func testRejectedNumbersWithWordingInTheSameSentence() {
        XCTAssertNil(code("Sign in", "Sign in to track order 448812"), "order")
        XCTAssertEqual(code("Sign in", "Your verification code is 482913 for order 771204"), "482913")
        XCTAssertNil(code("Sign in", "Your verification fee is USD 2000"), "money")
        XCTAssertNil(code("Sign in", "Your sign-in code arrives in 2026"), "a year")
        XCTAssertNil(code("Sign in", "Use your gift card sign-in code 482913"), "voucher")
        XCTAssertNil(code("Sign in", "Your sign-in reference number is 482913"), "number")
    }

    func testExactBoundaries() {
        let text = "Your verification code is 552019"
        func at(_ age: TimeInterval) -> String? {
            LoginCode.detect(context: ctx("Sign in", age: age), text: text, links: [], now: now)?.code
        }
        XCTAssertNil(at(15 * 60), "gone exactly at expires")
        XCTAssertEqual(at(15 * 60 - 1), "552019")
        XCTAssertEqual(at(-60), "552019")
        XCTAssertNil(at(-61))
    }

    func testHostileHTMLIsBounded() {
        let html = String(repeating: "<a href='https://x.example/'>", count: 20_000)
        let start = Date()
        _ = LoginCode.textAndLinks(from: .html(html))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        let many = String(repeating: "<a href='https://x.example/'>t</a>", count: 500)
        XCTAssertEqual(LoginCode.textAndLinks(from: .html(many)).links.count, 200)
    }

    // MARK: final fix wave

    /// M6: a number to call is not a code, and it no longer ties with the real one.
    func testANumberToCallIsNotACode() {
        XCTAssertEqual(code("Your sign-in code", "Your verification code is 482913. If you didn't request this code, call 555-0147."),
                       "482913", "the phone number must not tie with the real code")
        XCTAssertNil(code("Help", "If you didn't request a code, call 555-0147."), "a 3-4 digit group")
        XCTAssertNil(code("Help", "If this sign-in was not you, phone 5550147 now."), "after phone")
        XCTAssertNil(code("Help", "For help with your login, call us on 48291."), "within 3 tokens after call")
        XCTAssertNil(code("Help", "For help with your login, tel 48291."), "after tel")
    }

    /// I2: the plain-text pass reads the same first 256 KB as the anchor scan, so a hostile body cannot
    /// make it read megabytes.
    func testThePlainTextPassIsCappedLikeTheAnchorScan() {
        let filler = "<p>" + String(repeating: "word ", count: 60_000) + "</p>"   // 300 KB
        let late = LoginCode.textAndLinks(from: .html(filler + "<p>Your sign-in code is 552019.</p>")).text
        XCTAssertFalse(late.contains("552019"), "text past 256 KB is not read")
        let early = LoginCode.textAndLinks(from: .html("<p>Your sign-in code is 552019.</p>" + filler)).text
        XCTAssertTrue(early.contains("552019"))
    }

    /// M4 at the rule: subject, then snippet, then body.
    func testTheSnippetAnswersBeforeTheBody() {
        let snippet = "Your verification code is 482913. It expires in 10 minutes."
        let c = LoginCode.Context(subject: "Your account", snippet: snippet, senderAddress: "no-reply@example.com",
                                  receivedAt: now.addingTimeInterval(-60), labels: ["INBOX"])
        let body = snippet + " Questions? Reply with the code 1234 from your invoice."
        XCTAssertEqual(LoginCode.detect(context: c, text: "", links: [], now: now)?.code, "482913")
        XCTAssertEqual(LoginCode.detect(context: c, text: body, links: [], now: now)?.code, "482913")
        let noSnippet = LoginCode.Context(subject: "Your account", snippet: "Hello.", senderAddress: "no-reply@example.com",
                                          receivedAt: now.addingTimeInterval(-60), labels: ["INBOX"])
        XCTAssertEqual(LoginCode.detect(context: noSnippet, text: "Your sign-in code is 552019.", links: [], now: now)?.code,
                       "552019", "a snippet with no code leaves the body's answer")
    }

    /// Ruling H: the host shown is ASCII, punycode for an international name, with no format characters;
    /// a host that is not a DNS name is never offered.
    func testAShownHostIsAPlainDNSName() {
        XCTAssertEqual(LoginCode.displayHost(URL(string: "https://\u{0430}pple.com/login")!), "xn--pple-43d.com",
                       "a Cyrillic look-alike shows as punycode")
        XCTAssertEqual(LoginCode.displayHost(URL(string: "https://accounts.example.com/x")!), "accounts.example.com",
                       "a normal host unchanged")
        // One owner with GRE-574 (`ShownHost`), the stricter rule kept: a trailing dot is refused, not
        // stripped, so the shown host is the visited one letter for letter.
        XCTAssertNil(LoginCode.displayHost(URL(string: "https://Accounts.Example.COM./x")!), "a trailing dot")
        XCTAssertEqual(LoginCode.displayHost(URL(string: "https://Accounts.Example.COM/x")!), "accounts.example.com",
                       "a host is shown lowercased")
        let rlo = URL(string: "https://evil%E2%80%AEmoc.example.com/login")!
        XCTAssertEqual(rlo.host?.unicodeScalars.contains("\u{202E}"), true, "the fixture must hold U+202E once decoded")
        XCTAssertNil(LoginCode.displayHost(rlo), "a U+202E host is not a DNS name")
        XCTAssertNil(LoginCode.displayHost(URL(string: "https://x%20(y.example.com/login")!), "a %20( host")
        XCTAssertNil(LoginCode.displayHost(URL(string: "https://a..b.com/login")!), "an empty label")
        XCTAssertNil(LoginCode.displayHost(URL(string: "https://localhost/login")!), "no dot")
        XCTAssertNil(LoginCode.displayHost(URL(string: "https://-a.example.com/login")!), "a leading hyphen")
        XCTAssertEqual(LoginCode.displayable("a\u{202E}b\u{0007}c"), "abc", "Cf and Cc scalars are stripped")
    }

    /// Ruling H at the rule: a link whose host is not a DNS name is not offered, even on the sender's domain.
    func testALinkWithANonDNSHostIsNotOffered() {
        func link(_ url: String) -> URL? {
            LoginCode.detect(context: ctx("Sign in", from: "no-reply@example.com"), text: "",
                             links: [LoginCode.Link(text: "Sign in", url: URL(string: url)!)], now: now)?.link
        }
        XCTAssertNotNil(link("https://accounts.example.com/login"), "the control: a plain host is offered")
        XCTAssertNil(link("https://evil%E2%80%AEmoc.example.com/login"), "U+202E, percent-encoded")
        XCTAssertNil(link("https://x%20(y.example.com/login"), "%20(")
        XCTAssertNil(link("https://a..example.com/login"), "an empty label")
        // Hidden scalars: refused, never stripped then accepted. Foundation lets these through escaped.
        for (escaped, name) in [("%E2%80%AE", "U+202E"), ("%E2%80%8B", "U+200B"), ("%C2%AD", "U+00AD"), ("%E2%80%A8", "U+2028")] {
            let url = URL(string: "https://acc\(escaped)ounts.example.com/login")!
            XCTAssertNotNil(url.host, "the \(name) fixture must parse")
            XCTAssertNil(link(url.absoluteString), "a host holding \(name) gives no link")
            XCTAssertNil(LoginCode.displayHost(url), "a host holding \(name) is never shown")
        }
    }

    func testTheBarNamesTheShownHostEverywhere() {
        let url = URL(string: "https://\u{0430}pple.com/login")!
        let host = LoginCode.displayHost(url)!
        XCTAssertEqual(LoginCodeBar.linkCaption(host: host), "Sign-in link from xn--pple-43d.com")
        XCTAssertEqual(LoginCodeBar.openLabel(host: host), "Open sign-in link from xn--pple-43d.com")
        XCTAssertTrue(LoginCodeBar.tooltip(url).allSatisfy(\.isASCII))
    }

    /// A numeric host is an IPv4 address in a legacy spelling, loopback and LAN included: refused as a
    /// link host and as a sender domain. A name that merely starts with digits still qualifies.
    func testANumericHostIsNeverOffered() {
        func link(_ host: String, from sender: String) -> URL? {
            LoginCode.detect(context: ctx("Sign in", from: sender), text: "",
                             links: [LoginCode.Link(text: "Sign in", url: URL(string: "https://\(host)/login")!)], now: now)?.link
        }
        for host in ["1.2.3.4", "127.1", "0x7f.1", "0177.0.0.1"] {
            XCTAssertNil(LoginCode.dnsHost(URL(string: "https://\(host)/login")!), "\(host) is not a DNS name")
            XCTAssertNil(LoginCode.dnsName(domain: host), "\(host) as a sender domain")
            XCTAssertNil(link(host, from: "no-reply@\(host)"), "\(host): a spoofed sender on the same address")
        }
        XCTAssertNotNil(link("123mail.example.com", from: "no-reply@123mail.example.com"), "digits at the start of a name still qualify")
    }

    /// The host rules have one owner, `ShownHost` (GRE-574), and the stricter of the two branches' rules
    /// holds for sign-in links: user info, a backslash and a trailing dot are refused in a link's host, and
    /// a sender domain that is not a bare host is refused rather than cut at the first delimiter.
    func testSignInHostsFollowTheSharedStricterRules() throws {
        for url in ["https://user@accounts.example.com/login", "https://u:p@accounts.example.com/login",
                    "https://accounts.example.com\\@evil.com/login", "https://accounts.example.com./login",
                    "https://accounts.example.com.:443/login"] {
            let parsed = try XCTUnwrap(URL(string: url), url)
            XCTAssertNil(LoginCode.dnsHost(parsed), url)
            XCTAssertEqual(LoginCode.dnsHost(parsed), ShownHost.of(parsed), "one owner: \(url)")
        }
        for domain in ["example.com.", "example.com/x", "a@example.com", "example.com:443", "exa mple.com"] {
            XCTAssertNil(LoginCode.dnsName(domain: domain), domain)
        }
        XCTAssertEqual(LoginCode.dnsName(domain: "Example.COM"), "example.com")
        XCTAssertEqual(LoginCode.dnsName(domain: "m\u{00FC}nchen.example"), "xn--mnchen-3ya.example",
                       "an international sender domain in its xn-- form, as before")
    }
}

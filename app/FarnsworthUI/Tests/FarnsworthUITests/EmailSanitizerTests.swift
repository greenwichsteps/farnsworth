import XCTest
@testable import FarnsworthUI

final class EmailSanitizerTests: XCTestCase {
    private func doc(_ s: String) -> String { EmailSanitizer.document(fromEmailHTML: s, imagePolicy: .embeddedOnly) }

    func testStripsScriptAndContents() {
        let out = doc("<p>hi</p><script>alert(1)</script>")
        XCTAssertFalse(out.lowercased().contains("<script"))
        XCTAssertFalse(out.contains("alert(1)"))
        XCTAssertTrue(out.contains("<p>hi</p>"))
    }
    func testStripsEventHandlers() {
        XCTAssertFalse(doc("<img src=\"x\" onerror=\"alert(1)\">").lowercased().contains("onerror"))
    }
    func testStripsIframeObjectEmbedForm() {
        let out = doc("<iframe src=x></iframe><object></object><embed><form action=/><input></form>").lowercased()
        for t in ["<iframe", "<object", "<embed", "<form"] { XCTAssertFalse(out.contains(t), "\(t) survived") }
    }
    /// Security review H1: `<frameset>` right after `<body>` is honored by the HTML parser, so frames are
    /// stripped here as `<iframe>` is, and the CSP is no longer the only thing between a frame and a load.
    func testStripsFramesAndFramesets() {
        let out = doc("<body><frameset cols=*><frame src=https://t.example/a></frameset><frame src=https://t.example/b><p>hi</p>").lowercased()
        for t in ["<frameset", "<frame ", "t.example"] { XCTAssertFalse(out.contains(t), "\(t) survived") }
        XCTAssertTrue(out.contains("<p>hi</p>"))
    }
    func testStripsLinkBaseAndMetaRefresh() {
        let out = doc("<link rel=stylesheet href=x><base href=y><meta http-equiv=\"refresh\" content=\"0;url=z\">").lowercased()
        XCTAssertFalse(out.contains("<link"))
        XCTAssertFalse(out.contains("<base"))
        XCTAssertFalse(out.contains("http-equiv=\"refresh"))
    }
    func testNeutralizesJavascriptURL() {
        XCTAssertFalse(doc("<a href=\"javascript:alert(1)\">x</a>").lowercased().contains("javascript:"))
    }
    func testInjectsCSPAndKeepsBenignMarkupIncludingStyle() {
        let out = doc("<style>.a{color:red}</style><p style=\"color:blue\">hi</p><table><tr><td>c</td></tr></table>")
        XCTAssertTrue(out.contains("Content-Security-Policy"))
        XCTAssertTrue(out.contains("default-src 'none'"))
        XCTAssertTrue(out.contains("<style>.a{color:red}</style>"))
        XCTAssertTrue(out.contains("style=\"color:blue\""))
        XCTAssertTrue(out.contains("<table>"))
    }
    func testEmptyDoesNotCrash() { XCTAssertTrue(doc("").contains("<body>")) }

    // MARK: nothing in an email takes typing (founder, 2026-10-14)

    /// Form controls outside a `<form>` survived, and with JavaScript off they still focus and take
    /// typing, which is where Gmail-preset keys must not act (GRE-404). Removed whole, like `<form>`.
    func testStripsStandaloneFormControls() {
        let out = doc("<p>a</p><input type=text value=v><textarea name=t>typed</textarea>"
                      + "<select><option>one</option></select><p>b</p>").lowercased()
        for t in ["<input", "<textarea", "<select", "<option", "typed"] {
            XCTAssertFalse(out.contains(t), "\(t) survived")
        }
        XCTAssertTrue(out.contains("<p>a</p>"))
        XCTAssertTrue(out.contains("<p>b</p>"))
    }

    func testStripsUnclosedTextareaAndSelectOpeners() {
        let out = doc("<textarea><select>x").lowercased()
        XCTAssertFalse(out.contains("<textarea"))
        XCTAssertFalse(out.contains("<select"))
    }

    /// Every spelling of the attribute: bare, quoted either way, unquoted, any case.
    func testStripsContentEditable() {
        for attr in ["contenteditable", "contenteditable=\"true\"", "contenteditable='true'",
                     "contenteditable=true", "ContentEditable=\"plaintext-only\"", "contenteditable = \"\""] {
            let out = doc("<div \(attr) id=d>x</div>").lowercased()
            XCTAssertFalse(out.contains("contenteditable"), attr)
            XCTAssertTrue(out.contains("<div"), "the element itself stays: \(attr)")
        }
    }

    /// CSS can make a block editable with no attribute at all, and inline styles are kept on purpose.
    func testNeutralizesCSSUserModify() {
        let out = doc("<style>p{-webkit-user-modify:read-write}</style>"
                      + "<p style=\"user-modify: read-write\">x</p>").lowercased()
        XCTAssertFalse(out.contains("user-modify"))
        XCTAssertTrue(out.contains("<p style="), "the style attribute itself is kept")
    }

    /// Words in the TEXT of an email are not markup and must survive. The one exception is visible only
    /// to a copy: `contenteditable` gains an invisible U+2060 WORD JOINER wherever it appears, because
    /// HTML reads it as an attribute in places the attribute pass cannot see (founder policy 2026-10-14).
    func testLeavesTheWordsAloneInText() {
        let out = doc("<p>Please select an input and use the textarea; it is contenteditable.</p>")
        XCTAssertTrue(out.contains("Please select an input and use the textarea; it is content\u{2060}editable."))
    }

    /// Three routes HTML reads as a `contenteditable` attribute that no `\s`-anchored pattern matches (each
    /// live in WebKit before 2026-10-14): the word is broken wherever it is.
    func testBreaksContentEditableWhereTheAttributePassCannotSeeIt() {
        for html in ["<a href=\"x\"contenteditable>t</a>", "<a href='x'contenteditable>t</a>",
                     "<a/contenteditable>t</a>", "<a title=\">\" contenteditable>t</a>", "<a title=\">\" CONTENTEDITABLE>t</a>"] {
            let out = EmailSanitizer.stripped(html)
            XCTAssertFalse(out.lowercased().contains("contenteditable"), "\(html) -> \(out)")
            XCTAssertTrue(out.lowercased().contains("content\u{2060}editable"), "\(html) -> \(out)")
        }
    }

    // MARK: image policy (GRE-188 §6.2)

    /// Exact strings, so a directive widened anywhere fails here, not only a wrong `img-src`.
    func testTheCSPForEmbeddedOnlyAllowsDataImagesAndNothingRemote() {
        XCTAssertEqual(EmailSanitizer.csp(for: .embeddedOnly),
                       "default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'")
    }

    func testTheCSPForRemoteAllowedAddsHTTPSImagesOnly() {
        XCTAssertEqual(EmailSanitizer.csp(for: .remoteAllowed),
                       "default-src 'none'; style-src 'unsafe-inline'; img-src data: https:; base-uri 'none'; form-action 'none'")
    }

    func testTheDocumentCarriesItsPolicysCSP() {
        let embedded = EmailSanitizer.document(fromEmailHTML: "<p>hi</p>", imagePolicy: .embeddedOnly)
        let remote = EmailSanitizer.document(fromEmailHTML: "<p>hi</p>", imagePolicy: .remoteAllowed)
        XCTAssertTrue(embedded.contains("content=\"\(EmailSanitizer.csp(for: .embeddedOnly))\""))
        XCTAssertTrue(remote.contains("content=\"\(EmailSanitizer.csp(for: .remoteAllowed))\""))
        XCTAssertFalse(embedded.contains("https:"))
    }

    // MARK: cleartext (GRE-467 item 2, founder decision 2026-09-23)

    /// Allowing a sender's images must not allow CLEARTEXT ones. Measured in GRE-188's sandbox review:
    /// `http:` loads reach non-loopback LAN addresses, so an allowed sender could make blind GETs at
    /// devices on the reader's own network, and anyone on the path sees which messages are opened.
    func testAllowingImagesDoesNotAllowCleartextOnes() {
        let allowed = EmailSanitizer.csp(for: .remoteAllowed)
        XCTAssertTrue(allowed.contains("img-src data: https:"), allowed)
        XCTAssertFalse(allowed.contains("http:"), "cleartext images are allowed again: \(allowed)")
    }

    // MARK: what a sender WROTE stays (2026-12-18 review, report 7 findings 1 and 2)

    func testTextThatLooksLikeAnEventHandlerIsUntouched() {
        for text in ["&lt;button onClick={save}&gt;Save&lt;/button&gt;", "set once = true and go",
                     "export ONBOARDING_URL=https://x.example/a b", "Option one = cheaper, option two = faster",
                     "on_failure = retry", "if a < b then onset=\"x\""] {
            for html in [text, "<pre class=\"code\">\(text)</pre>", "<a title='>'>\(text)</a> \(text)"] {
                XCTAssertEqual(EmailSanitizer.stripped(html), html)
            }
        }
    }

    /// A value is not an attribute name, so a tooltip or a link keeps its words.
    func testAnAttributeValueThatLooksLikeAHandlerIsUntouched() {
        let html = "<img alt=\"Get one = free\" src=x><a href='/?a=1 once=2'>y</a>"
        XCTAssertEqual(EmailSanitizer.stripped(html), html)
    }

    /// Every place HTML takes an attribute name, and the places a reader that loses its way (a `>` inside
    /// a value, a quote inside a comment or a style) would miss.
    static let handlerRoutes = [
        "<img src=x onerror=go()>", "<IMG SRC=x ONERROR = 'go()'>", "<img src=\"x\"onerror=go()>",
        "<img src='x'onerror=go()>", "<img/onerror=go()/src=x>", "<img title=\">\" onerror=go() src=x>",
        "<img title='a>b\"' onerror=go() src=x>", "<img src=x\nonerror\n=\ngo()>", "<img a = onerror=go() onerror=go() src=x>",
        "<!-- <a title=\" --><img src=x onerror=go()>", "<style><a title=\"</style><img src=x onerror=go()>",
        "<svg><![CDATA[ > <a title=\" ]]><img src=x onerror=go()></svg>", "<a title=\"<b\" onclick=go()>x</a>",
        "<svg/onload=go()>", "<a b='<i c=\"' onclick=go()>x</a>", "<img =x onerror=go() src=x>",
        "<img src=x onerror=\"go()\" onerror>", "<form onsubmit=go()><p onclick=go()>x</p></form>",
        "<img src=x on<link>error=go()>", "<p <form a>onclick=go()>x</p>",
    ]

    func testNoHandlerNameSurvivesInsideATag() {
        for html in Self.handlerRoutes {
            let out = EmailSanitizer.stripped(html).lowercased()
            for name in ["onerror", "onclick", "onload", "onsubmit"] {
                // `a = onerror=go()` is a VALUE, which HTML never runs.
                // A name that already starts with a joiner is unknown too.
                let live = out.replacingOccurrences(of: "= onerror", with: "").replacingOccurrences(of: "\u{2060}on", with: "")
                XCTAssertFalse(live.contains(name), "\(html) -> \(out)")
            }
        }
    }

    func testAFormLosesItsTagsAndKeepsItsContent() {
        XCTAssertEqual(EmailSanitizer.stripped("<form method=post action=\"/x\"><p>How did we do?</p><input name=a></form>z"),
                       "<p>How did we do?</p>z")
        XCTAssertEqual(EmailSanitizer.stripped("<FORM><table><tr><td>a<form>b</form>c</td></tr></table></FORM >"),
                       "<table><tr><td>a\u{2060}b\u{2060}c</td></tr></table>")
        XCTAssertEqual(EmailSanitizer.stripped("<p>a</p><form><p>never closed</p>"), "<p>a</p><p>never closed</p>")
    }

    /// What was only removed because its form was: each has its own pass, which now has to do the work.
    func testNothingActiveSurvivesInsideAForm() {
        let out = EmailSanitizer.stripped("<form><form action=https://t.example><script>go()</script><iframe src=x></iframe>"
            + "<input type=image src=https://t.example><textarea>t</textarea><select><option>o</select>"
            + "<button formaction=https://t.example onclick=go()>Send</button></form><scr<form>ipt>x</form>").lowercased()
        for t in ["<form", "</form", "<script", "go()</", "<iframe", "<input", "<textarea", "<select", "onclick"] {
            XCTAssertFalse(out.contains(t), "\(t) survived: \(out)")
        }
        XCTAssertTrue(out.contains("send</button>"))
    }
}

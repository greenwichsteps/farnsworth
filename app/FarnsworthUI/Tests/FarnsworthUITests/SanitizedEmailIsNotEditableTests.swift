import XCTest
import AppKit
import WebKit
@testable import FarnsworthUI

/// The sanitizer's half of "nothing typed into an email acts on mail" (founder, 2026-10-14), proved on a
/// real loaded email view rather than on strings: after `EmailSanitizer.document`, no route a sender has
/// (a form control, `contenteditable`, CSS `user-modify`) leaves anything that takes keyboard focus as
/// editable content. The router's `inputContext` check (GRE-404) is the other half; each holds alone.
@MainActor
final class SanitizedEmailIsNotEditableTests: XCTestCase {
    /// `contenteditable` where HTML takes it as an attribute but no whitespace precedes it, or past a `>`
    /// inside a value: the attribute pass never matched these (fixed 2026-10-14 by breaking the word
    /// everywhere, `EmailSanitizer.stripped`).
    static let unanchoredRoutes = [
        ("q2", "<a id=q2 href=\"x\"contenteditable>x</a>"),
        ("q1", "<a id=q1 href='x'contenteditable>x</a>"),
        ("sl", "<a id=\"sl\"/contenteditable>x</a>"),
        ("gt", "<a id=gt title=\">\" contenteditable>x</a>"),
    ]

    func testNoEditableRouteSurvivesTheSanitizer() async {
        let routes = [
            ("ta", "<textarea id=ta>x</textarea>"),
            ("in", "<input id=in type=text value=x>"),
            ("se", "<select id=se><option>x</option></select>"),
            ("ce", "<div id=ce contenteditable=true tabindex=0>x</div>"),
            ("um", "<div id=um tabindex=0 style=\"-webkit-user-modify:read-write\">x</div>"),
        ] + Self.unanchoredRoutes
        for (id, html) in routes {
            let f = EditableEmailFixture()
            await f.load("<p>mail</p>" + html, sanitized: true)
            await f.focus(id: id)
            let editable = await f.waitForInputContext(true, timeout: .milliseconds(600))
            XCTAssertFalse(editable, "\(id): the sanitized email still has something that takes typing")
            f.close()
        }
    }

    /// CSS `user-modify` written so the sanitizer's text match never sees it: an HTML character reference
    /// (decoded inside an attribute value), a CSS escape, a `<style>` block, and an inline `!important`
    /// (which beats any `!important` rule a document style sheet could add). The view's read-only script
    /// (`EmailReadOnly`) holds for each, whatever the spelling, because it reads the RESOLVED style.
    static let encodedUserModify = [
        ("en", "<div id=en tabindex=0 style=\"-webkit-user-modify&#58;read-write\">x</div>"),
        ("el", "<div id=el tabindex=0 style=\"-webkit-user-modif&#121;:read-write\">x</div>"),
        ("cs", "<div id=cs tabindex=0 style=\"-webkit-user-modif\\79 :read-write\">x</div>"),
        ("sb", "<style>#sb{-webkit-user-modif\\79 :read-write}</style><div id=sb tabindex=0>x</div>"),
        ("im", "<div id=im tabindex=0 style=\"-webkit-user-modif&#121;:read-write !important\">x</div>"),
    ]

    func testEncodedUserModifyIsNotEditableInTheProductionView() async {
        for (id, html) in Self.encodedUserModify {
            let f = EditableEmailFixture(readOnlyScript: true)
            await f.load("<p>mail</p>" + html, sanitized: true)
            await f.focus(id: id)
            let editable = await f.waitForInputContext(true, timeout: .milliseconds(600))
            XCTAssertFalse(editable, "\(id): the email view still lets this take typing")
            f.close()
        }
    }

    /// Without the read-only script, the SANITIZED document still takes typing on each of those routes:
    /// the script is what holds, and the test above cannot pass vacuously.
    func testEncodedUserModifySurvivesTheSanitizerAlone() async {
        for (id, html) in Self.encodedUserModify {
            let f = EditableEmailFixture()
            await f.load("<p>mail</p>" + html, sanitized: true)
            await f.focus(id: id)
            let editable = await f.waitForInputContext(true)
            XCTAssertTrue(editable, "\(id): should take typing without the script, or this proves nothing")
            f.close()
        }
    }

    /// The script pins EVERY element, not only those editable when it runs: a style that applies later
    /// (`:focus`, `:hover`) would otherwise make an element editable after the check. Asserted on the
    /// DOM, since a headless window is never active and so never matches `:focus` (2026-11-02).
    func testEveryElementIsPinnedReadOnly() async {
        let f = EditableEmailFixture(readOnlyScript: true)
        await f.load("<style>#pf:focus{-webkit-user-modif\\79 :read-write !important}</style>"
                     + "<div id=pf tabindex=0>x</div><table><tr><td><span>y</span></td></tr></table>", sanitized: true)
        let unpinned = await f.evaluate(Self.countUnpinned)
        XCTAssertEqual(unpinned, "0")
        f.close()
    }

    /// The quote fold wraps loose text after the quote in spans it CREATES; made after the pin, a
    /// sender's `span{...!important}` would make them editable. The fold runs before read-only.
    func testTheFoldsOwnSpansArePinnedToo() async {
        let f = EditableEmailFixture(readOnlyScript: true, folds: true)
        await f.load("<style>span{-webkit-user-modif\\79 :read-write !important}</style><p>reply</p>"
                     + "<div class=\"gmail_quote\">quoted</div>loose text after the quote", sanitized: true)
        let spans = await f.evaluate("String(document.querySelectorAll('span').length)")
        XCTAssertNotEqual(spans, "0", "the fold should have wrapped the loose text, or this proves nothing")
        let unpinned = await f.evaluate(Self.countUnpinned)
        XCTAssertEqual(unpinned, "0")
        f.close()
    }

    static let countUnpinned = """
        String([...document.querySelectorAll('*')].filter(e =>
          e.style.getPropertyValue('-webkit-user-modify') !== 'read-only'
          || e.style.getPropertyPriority('-webkit-user-modify') !== 'important').length)
        """

    /// Declarative shadow DOM (`<template shadowrootmode>`) attaches content the script cannot reach,
    /// and, CLOSED, that no script of ours can reach at all; WebKit parses it from an email (probed
    /// 2026-11-02: the inner element resolved `read-write`). The sanitizer breaks the attribute name, so
    /// the template stays an inert template. Observed through the template itself: a parsed declarative
    /// root CONSUMES its template, and a closed root is invisible to `shadowRoot`.
    static let shadowRoutes = [
        ("so", "<div id=so><template shadowrootmode=open><div style=\"-webkit-user-modif&#121;:read-write\">x</div></template></div>"),
        ("sc", "<div id=sc><template shadowrootmode=closed><div>x</div></template></div>"),
        ("su", "<div id=su><template SHADOWROOTMODE=closed><div>x</div></template></div>"),
        ("sl", "<div id=sl><template shadowroot=open><div>x</div></template></div>"),
    ]

    func testNoShadowRootIsAttachedFromAnEmail() async {
        for (id, html) in Self.shadowRoutes {
            let f = EditableEmailFixture(readOnlyScript: true)
            await f.load(html, sanitized: true)
            let templates = await f.evaluate("String(document.querySelectorAll('template').length)")
            XCTAssertEqual(templates, "1", "\(id): the template was consumed, so a shadow root was attached")
            f.close()
        }
    }

    /// Unsanitized, the declarative routes WebKit supports do attach (their template is consumed), so
    /// the test above cannot pass vacuously. `sl` (the pre-standard `shadowroot`) is not in this list:
    /// it is broken by the same word break, and whether this WebKit still honours it does not matter.
    func testDeclarativeShadowRootsAttachWhenUnsanitized() async {
        for (id, html) in Self.shadowRoutes where id != "sl" {
            let f = EditableEmailFixture()
            await f.load(html, sanitized: false)
            let templates = await f.evaluate("String(document.querySelectorAll('template').length)")
            XCTAssertEqual(templates, "0", "\(id): should attach unsanitized, or this proves nothing")
            f.close()
        }
    }

    /// The same routes WITHOUT the sanitizer do take typing, so the test above cannot pass vacuously
    /// (a fixture that never focused anything would also see no input context).
    func testTheSameRoutesAreEditableWhenNotSanitized() async {
        for (id, html) in [("ta", "<textarea id=ta>x</textarea>"),
                           ("ce", "<div id=ce contenteditable=true>x</div>"),
                           ("um", "<div id=um tabindex=0 style=\"-webkit-user-modify:read-write\">x</div>")]
                + Self.unanchoredRoutes {
            let f = EditableEmailFixture()
            await f.load("<p>mail</p>" + html, sanitized: false)
            await f.focus(id: id)
            let editable = await f.waitForInputContext(true)
            XCTAssertTrue(editable, "\(id): the unsanitized control should take typing, or this proves nothing")
            f.close()
        }
    }

    /// The sanitizer's reading of a tag against WebKit's own: over every handler route, and a seeded fuzz
    /// of the tokens that make the two disagree, no element WebKit builds has an attribute named `on...`.
    /// (JavaScript is off in the email view either way; this is the backstop's own proof.)
    ///
    /// Parsed by `DOMParser` (the same HTML parser, an inert document) in a view with JavaScript ON: with
    /// it off, as the email view has it, WebKit drops handler attributes itself and nothing could be seen.
    func testWebKitSeesNoHandlerAttribute() async throws {
        let tokens = ["<a", "<img", "<svg>", "<style>", "</style>", "<!--", "-->", "<![CDATA[", "]]>", "<title>", "</title>",
                      " ", "/", ">", "=", "\"", "'", "x", " t=\"", " t='", " onclick=1", "onclick", "/onload=x",
                      "<form>", "</form>", "<link>", " contenteditable", "&gt;", "&#62;", "<b"]
        var rng = SplitMix64(seed: 0x0C11C)
        var corpus = EmailSanitizerTests.handlerRoutes
        for _ in 0..<20_000 {
            corpus.append((0..<(Int(rng.next() % 30) + 4)).map { _ in tokens[Int(rng.next() % UInt64(tokens.count))] }.joined())
        }
        let web = WKWebView(frame: .zero)   // blank, JavaScript on: the corpus is only ever parsed in it
        /// The positions in `html` whose parse has a handler attribute, inside a template too.
        func withHandlers(_ html: [String]) async throws -> [Int] {
            let json = String(decoding: try JSONEncoder().encode(html), as: UTF8.self)
            let found = try await web.evaluateJavaScript("""
                JSON.stringify(\(json).flatMap((h, i) => [...new DOMParser().parseFromString(h, 'text/html').querySelectorAll('*')]
                  .some(e => e.getAttributeNames().some(n => /^on[a-z]/i.test(n))) ? [i] : []))
                """)
            return try JSONDecoder().decode([Int].self, from: Data(try XCTUnwrap(found as? String).utf8))
        }
        let live = try await withHandlers(corpus)
        XCTAssertGreaterThan(live.count, 1000, "unsanitized, the corpus must have handlers, or this proves nothing")
        for i in try await withHandlers(corpus.map(EmailSanitizer.stripped)) {
            XCTFail("\(corpus[i].debugDescription) -> \(EmailSanitizer.stripped(corpus[i]).debugDescription)")
        }
        print("handler fuzz: WebKit saw a handler in \(live.count) of \(corpus.count) unsanitized")
    }
}

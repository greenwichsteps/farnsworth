import XCTest
import AppKit
@testable import FarnsworthUI

/// GRE-574 re-review: the Unsubscribe sheet goes on the presenting view's window (never the key window,
/// never a modal session), comes down when its dialog goes, and asks each question once. And every host
/// it shows is ASCII.
@MainActor
final class UnsubscribeSheetTests: XCTestCase {
    private func dialog(_ stage: UnsubscribeDialog.Stage? = nil, id: String = "m1") -> UnsubscribeDialog {
        let offer = UnsubscribeOffer.parse(listUnsubscribe: "<https://list.example/u>", post: "List-Unsubscribe=One-Click")!
        return UnsubscribeDialog(messageID: id, accountID: "a", accountEmail: nil, sender: "News", offer: offer,
                                 paneTarget: .thread(account: "a", id: "T"), archiveTarget: nil,
                                 stage: stage ?? .confirm(offer.best))
    }

    func testTheDecisions() {
        let d = dialog(), other = dialog(id: "m2")
        XCTAssertEqual(UnsubscribeSheetDecision.decide(showing: nil, wanted: d, answered: nil, hasWindow: false), .wait)
        XCTAssertEqual(UnsubscribeSheetDecision.decide(showing: nil, wanted: d, answered: nil, hasWindow: true), .present(d))
        XCTAssertEqual(UnsubscribeSheetDecision.decide(showing: d, wanted: d, answered: nil, hasWindow: true), .nothing)
        XCTAssertEqual(UnsubscribeSheetDecision.decide(showing: d, wanted: nil, answered: nil, hasWindow: true), .dismiss,
                       "the dialog went (selection moved): the sheet must come down")
        XCTAssertEqual(UnsubscribeSheetDecision.decide(showing: d, wanted: other, answered: nil, hasWindow: true), .dismiss)
        XCTAssertEqual(UnsubscribeSheetDecision.decide(showing: nil, wanted: d, answered: d, hasWindow: true), .nothing,
                       "an answered question is not asked again while the coordinator catches up")
    }

    private final class Fakes {
        var begun: [(NSAlert, NSWindow)] = []
        var ended: [NSAlert] = []
        var finish: [(NSApplication.ModalResponse) -> Void] = []
        var acted: [(UnsubscribeDialog, UnsubscribeDialog.Choice?)] = []
    }

    private func controller(_ f: Fakes) -> UnsubscribeSheetController {
        let c = UnsubscribeSheetController(begin: { alert, window, done in f.begun.append((alert, window)); f.finish.append(done) },
                                           end: { alert, _ in f.ended.append(alert) })
        c.act = { f.acted.append(($0, $1)) }
        return c
    }

    /// The window is the one the presenting VIEW is in, and nothing goes up before it has one.
    func testItPresentsOnTheViewsWindowOnceItHasOne() throws {
        let f = Fakes(), c = controller(f)
        // The representable's own view, wired as `makeNSView` wires it.
        let view = UnsubscribeAlertHost.WindowWatchingView()
        view.onWindow = { c.attach(to: $0) }
        let d = dialog()
        c.update(wanted: d)
        XCTAssertTrue(f.begun.isEmpty, "no window yet: wait, never a modal session")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled],
                              backing: .buffered, defer: true)
        let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        other.makeKey()
        window.contentView?.addSubview(view)
        XCTAssertEqual(f.begun.count, 1)
        XCTAssertTrue(try XCTUnwrap(f.begun.first).1 === window, "the sheet must go on the view's own window")
    }

    func testAGoneDialogTakesTheSheetDownAndDoesNothing() throws {
        let f = Fakes(), c = controller(f)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        c.attach(to: window)
        c.update(wanted: dialog())
        c.update(wanted: nil)
        XCTAssertEqual(f.ended.count, 1)
        XCTAssertTrue(f.ended.first === f.begun.first?.0)
        try XCTUnwrap(f.finish.first)(.abort)   // the completion our endSheet triggers
        XCTAssertTrue(f.acted.isEmpty, "a sheet we took down is not an answer")
    }

    func testAnAnswerIsActedOnOnceAndTheNextQuestionFollows() throws {
        let f = Fakes(), c = controller(f)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        c.attach(to: window)
        let d = dialog()
        c.update(wanted: d)
        try XCTUnwrap(f.finish.first)(.alertSecondButtonReturn)
        XCTAssertEqual(f.acted.count, 1)
        XCTAssertEqual(f.acted.first?.1?.action, .unsubscribe(d.offer.best))
        c.update(wanted: d)   // the coordinator has not caught up yet
        XCTAssertEqual(f.begun.count, 1, "the same question was asked twice")
        var archive = d
        archive.stage = .archive(d.offer.best)
        c.update(wanted: archive)
        XCTAssertEqual(f.begun.count, 2)
        XCTAssertEqual(f.begun.last?.0.buttons.map(\.title), ["Archive", "Keep"])
    }

    // MARK: shown hosts

    func testAHomographHostIsShownInItsASCIIForm() throws {
        let url = try XCTUnwrap(URL(string: "https://\u{0430}pple.com/u"))
        XCTAssertEqual(ShownHost.of(url), "xn--pple-43d.com")
        let d = UnsubscribeDialog(messageID: "m", accountID: "a", accountEmail: nil, sender: "S",
                                  offer: UnsubscribeOffer.parse(listUnsubscribe: "<https://\u{0430}pple.com/u>", post: nil)!,
                                  paneTarget: nil, archiveTarget: nil, stage: .confirm(.web(url)))
        XCTAssertEqual(d.message, "The unsubscribe page at xn--pple-43d.com will open in your browser.")
        XCTAssertEqual(UnsubscribeDialog.reason(.unreachable, url: url), "xn--pple-43d.com could not be reached.")
    }

    /// A Unicode label smuggled percent-encoded keeps its "%" in what Foundation would request, so it is
    /// refused rather than shown in a form that differs from the destination.
    func testAPercentEncodedUnicodeHostIsRefused() throws {
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<https://m%C3%BCnchen.example/u>", post: nil))
        XCTAssertNil(ShownHost.of(host: "m%C3%BCnchen.example"))
    }

    /// Display and destination are one string: a host holding a hidden scalar is REFUSED at parse, never
    /// cleaned and accepted. Probed: Foundation refuses a raw U+202E (no URL) and drops a raw U+200B,
    /// U+00AD or U+FEFF from the host itself (so the request goes to the clean name it shows); the
    /// percent-encoded forms survive into the host, and those are refused here.
    func testAHostWithAHiddenScalarIsRefusedAtParse() throws {
        for hidden in ["%E2%80%8B", "%E2%80%AE", "%C2%AD", "%EF%BB%BF", "%E2%80%A8", "%07"] {
            let header = "<https://ev\(hidden)il.example/u>"
            XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: header, post: "List-Unsubscribe=One-Click"), hidden)
        }
        XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<https://ev\u{202E}il.example/u>", post: nil),
                     "a raw override: Foundation builds no URL")
        // A raw zero-width space is dropped by Foundation from the host it will request; shown == requested.
        let zw = try XCTUnwrap(UnsubscribeOffer.parse(listUnsubscribe: "<https://ev\u{200B}il.example/u>", post: nil))
        XCTAssertEqual(zw.web?.host, "evil.example")
        XCTAssertEqual(ShownHost.of(try XCTUnwrap(zw.web)), zw.web?.host)
        XCTAssertNil(ShownHost.of(host: "evil\u{202E}moc.example"), "never strip-then-accept")
        XCTAssertNotNil(UnsubscribeOffer.parse(listUnsubscribe: "<https://list.example/u>", post: nil),
                        "a normal host is still offered")
    }

    /// Final review: a host that is not a DNS name is refused, so the method is not offered at all.
    func testAHostThatIsNotADNSNameIsRefusedNotShown() throws {
        for bad in ["evil.com%20(verified%20apple.com)", "a..b.com", "-x.com", "x-.com", "localhost",
                    String(repeating: "a", count: 64) + ".com"] {
            XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<https://\(bad)/u>", post: "List-Unsubscribe=One-Click"), bad)
        }
        let mixed = try XCTUnwrap(UnsubscribeOffer.parse(
            listUnsubscribe: "<https://evil.com%20(verified%20apple.com)/u>, <mailto:u@list.example>",
            post: "List-Unsubscribe=One-Click"))
        XCTAssertNil(mixed.oneClick, "the method that depends on the bad host is not offered")
        XCTAssertNil(mixed.web)
        XCTAssertEqual(mixed.email?.to, "u@list.example")
    }

    /// Security review, 2026-12-08: names that only mean something on the user's own network (a printer,
    /// a router, a NAS) are refused like numeric hosts. No public list's unsubscribe lives there.
    func testHomeNetworkNamesAreRefused() {
        for bad in ["printer.local", "router.lan", "nas.home.arpa", "box.internal", "x.localhost", "PRINTER.LOCAL"] {
            XCTAssertNil(ShownHost.of(host: bad), bad)
            XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<https://\(bad)/u>", post: "List-Unsubscribe=One-Click"), bad)
        }
        XCTAssertNotNil(ShownHost.of(host: "local.example.com"), "only the last labels count")
    }

    /// A numeric host in any legacy form would let a confirmed POST reach the user's own Mac or router.
    func testNumericHostsAreRefused() {
        for bad in ["1.2.3.4", "127.1", "0x7f.1", "0177.0.0.1", "10.0.0.1", "192.168.0.0x1"] {
            XCTAssertNil(ShownHost.of(host: bad), bad)
            XCTAssertNil(UnsubscribeOffer.parse(listUnsubscribe: "<https://\(bad)/u>", post: "List-Unsubscribe=One-Click"), bad)
        }
        XCTAssertNotNil(UnsubscribeOffer.parse(listUnsubscribe: "<https://123mail.example.com/u>", post: nil),
                        "digits in a label that is not the last are fine")
        XCTAssertNotNil(UnsubscribeOffer.parse(listUnsubscribe: "<https://list.example/u>", post: nil))
    }

    func testANormalHostIsShownUnchanged() throws {
        XCTAssertEqual(ShownHost.of(try XCTUnwrap(URL(string: "https://news.list-mail.example.com/u?t=1"))),
                       "news.list-mail.example.com")
    }

    func testLineAndParagraphSeparatorsAreStrippedFromASubject() {
        XCTAssertEqual(UnsubscribeOffer.shownSafely("a\u{2028}b\u{2029}c"), "abc")
    }
}

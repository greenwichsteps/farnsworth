import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI

/// GRE-532: the recipient field's own suggestion list, so long addresses show in full.
@MainActor
final class RecipientSuggestionListTests: XCTestCase {
    private func s(_ name: String, _ email: String) -> RecipientSuggestion {
        RecipientSuggestion(completion: "\(name) <\(email)>, ", title: name, detail: email)
    }
    private lazy var three = [s("Ann", "ann@x.com"), s("Bob", "bob@x.com"), s("Cy", "cy@x.com")]

    func testTheFirstIsHighlightedAndReturnTakesIt() {
        var nav = SuggestionNavigation()
        nav.update(three, for: "a")
        XCTAssertEqual(nav.highlighted, 0)
        XCTAssertEqual(nav.accept(), "Ann <ann@x.com>, ")
        XCTAssertFalse(nav.isShowing, "taken, the list goes")
    }

    /// Review 3-compose-send #6: with a complete address typed, Return or Tab never swaps it for a
    /// different, longer one: nothing is highlighted unless the first suggestion IS what was typed.
    func testACompleteAddressIsNotReplacedByAnotherOnTab() {
        var nav = SuggestionNavigation()
        nav.update([s("Jo", "jo@firm.com")], for: "jo@firm.co")
        XCTAssertTrue(nav.isShowing, "still offered, for a click or the arrow keys")
        XCTAssertNil(nav.highlighted)
        XCTAssertNil(nav.accept(), "Tab must move on with the typed address")
        nav.update([s("Sam", "sam@acme.com"), s("Sam AU", "sam@acme.com.au")], for: "Ann <ann@x.com>, sam@acme.com")
        XCTAssertEqual(nav.highlighted, 0, "the exact address, first, is still taken with its name")
        // A highlight kept from a shorter prefix does not survive onto a different address.
        nav.update([s("Sam AU", "sam@acme.com.au")], for: "sam@acme.c")
        XCTAssertEqual(nav.highlighted, 0)
        nav.update([s("Sam", "sam@acme.com"), s("Sam AU", "sam@acme.com.au")], for: "sam@acme.com")
        XCTAssertEqual(nav.highlighted, 0)
    }

    func testArrowsMoveAndStopAtTheEnds() {
        var nav = SuggestionNavigation()
        nav.update(three, for: "a")
        XCTAssertTrue(nav.move(1)); XCTAssertTrue(nav.move(1)); XCTAssertTrue(nav.move(1))
        XCTAssertEqual(nav.highlighted, 2)
        XCTAssertTrue(nav.move(-1)); XCTAssertTrue(nav.move(-1)); XCTAssertTrue(nav.move(-1))
        XCTAssertEqual(nav.highlighted, 0)
        XCTAssertEqual(nav.accept(), "Ann <ann@x.com>, ")
    }

    /// With no list, every key does what it does in any text field: Return, Tab and the arrows pass.
    func testWithNoListTheKeysPassThrough() {
        var nav = SuggestionNavigation()
        XCTAssertFalse(nav.move(1))
        XCTAssertNil(nav.accept())
        XCTAssertFalse(nav.dismiss(at: "x"))
        nav.update([], for: "zz")
        XCTAssertNil(nav.accept())
    }

    func testEscapeHidesUntilTheTextChanges() {
        var nav = SuggestionNavigation()
        nav.update(three, for: "a")
        XCTAssertTrue(nav.dismiss(at: "a"))
        nav.update(three, for: "a")
        XCTAssertFalse(nav.isShowing, "the same text does not bring it back")
        nav.update(three, for: "an")
        XCTAssertTrue(nav.isShowing, "typing on does")
    }

    /// Typing on keeps the highlight on the person it was on, while they are still offered.
    func testTheHighlightFollowsItsSuggestion() {
        var nav = SuggestionNavigation()
        nav.update(three, for: "a")
        _ = nav.move(1)
        nav.update([three[2], three[1]], for: "ab")
        XCTAssertEqual(nav.highlighted, 1)
        nav.update([three[2]], for: "abc")
        XCTAssertEqual(nav.highlighted, 0, "gone: back to the first")
    }

    func testAClickTakesThatRow() {
        var nav = SuggestionNavigation()
        nav.update(three, for: "a")
        XCTAssertEqual(nav.choose(2), "Cy <cy@x.com>, ")
        XCTAssertNil(nav.choose(5))
    }

    /// The point of the issue: a long address is drawn whole, wider than the platform list allowed.
    func testALongAddressIsDrawnWhole() {
        let long = s("Alexandra Montgomery-Fitzgerald", "alexandra.montgomery-fitzgerald@a-very-long-company-domain.example.com")
        let host = NSHostingView(rootView: SuggestionList(items: [long, s("Bo", "bo@x.com")], highlighted: 0,
                                                          palette: .light, choose: { _ in }))
        let font = NSFont.systemFont(ofSize: FontSize.sm)
        let needed = ((long.title + "  " + long.detail!) as NSString).size(withAttributes: [.font: font]).width
        XCTAssertGreaterThan(host.fittingSize.width, needed, "the row is cut short")
    }

    /// The list never takes the keyboard: typing stays in the field.
    func testThePanelSitsUnderTheFieldAndNeverBecomesKey() throws {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let anchor = NSView(frame: NSRect(x: 60, y: 200, width: 300, height: 20))
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        window.contentView!.addSubview(anchor)
        window.makeKeyAndOrderFront(nil)
        let panel = SuggestionPanel()
        panel.show(AnyView(SuggestionList(items: three, highlighted: 0, palette: .light, choose: { _ in })), below: anchor)
        let child = try XCTUnwrap(window.childWindows?.first)
        XCTAssertFalse(child.canBecomeKey)
        let field = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        XCTAssertLessThanOrEqual(child.frame.maxY, field.minY, "below the field")
        XCTAssertGreaterThanOrEqual(child.frame.width, field.width, "at least as wide as the field")
        panel.hide()
        XCTAssertTrue(window.childWindows?.isEmpty ?? true)
        window.orderOut(nil)
    }
}

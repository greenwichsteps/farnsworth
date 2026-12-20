import XCTest
import WebKit
@testable import FarnsworthUI

/// A wide email's sideways bar is pinned to the bottom of the pane while the email runs past it
/// (founder, 2026-11-09): the email's own bar is at its very bottom, out of reach while reading the top.
final class EmailHorizontalScrollTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 500, height: 1200)

    func testThePinnedBarSitsOnTheBottomOfTheVisiblePart() {
        let visible = CGRect(x: 0, y: 100, width: 500, height: 400)
        XCTAssertEqual(EmailHorizontalScroll.pinnedFrame(bounds: bounds, visible: visible, thickness: 15, overflows: true),
                       CGRect(x: 0, y: 485, width: 500, height: 15))
    }

    func testNoPinnedBarOnceTheEmailsOwnBarIsInView() {
        let bottom = CGRect(x: 0, y: 900, width: 500, height: 300)
        XCTAssertNil(EmailHorizontalScroll.pinnedFrame(bounds: bounds, visible: bottom, thickness: 15, overflows: true))
    }

    func testNoPinnedBarForAnEmailThatFits() {
        let visible = CGRect(x: 0, y: 0, width: 500, height: 400)
        XCTAssertNil(EmailHorizontalScroll.pinnedFrame(bounds: bounds, visible: visible, thickness: 15, overflows: false))
    }

    func testNoPinnedBarOverASliverOfEmail() {
        // The email's top just peeks in above the pane's bottom edge (the message header fills the rest).
        let sliver = CGRect(x: 0, y: 0, width: 500, height: 30)
        XCTAssertNil(EmailHorizontalScroll.pinnedFrame(bounds: bounds, visible: sliver, thickness: 15, overflows: true))
        XCTAssertNil(EmailHorizontalScroll.pinnedFrame(bounds: bounds, visible: .zero, thickness: 15, overflows: true))
    }

    func testTheKnobFollowsThePage() {
        let p = EmailHorizontalScroll.Position(left: 50, width: 600, client: 500)
        XCTAssertTrue(p.overflows)
        XCTAssertEqual(p.knobValue, 0.5, accuracy: 1e-9)
        XCTAssertEqual(p.knobProportion, 500.0 / 600, accuracy: 1e-9)
        XCTAssertEqual(p.left(forKnob: 1), 100)
        XCTAssertEqual(p.left(forKnob: 2), 100, "clamped to the page")
    }

    func testPagingKeepsASliverAndStopsAtTheEnds() {
        let p = EmailHorizontalScroll.Position(left: 0, width: 2000, client: 500)
        XCTAssertEqual(p.left(paging: true), 460)
        XCTAssertEqual(p.left(paging: false), 0)
        XCTAssertEqual(EmailHorizontalScroll.Position(left: 1400, width: 2000, client: 500).left(paging: true), 1500)
    }

    func testAPageWithinAPointOfFittingDoesNotOverflow() {
        XCTAssertFalse(EmailHorizontalScroll.Position(left: 0, width: 500.5, client: 500).overflows)
        XCTAssertNil(EmailHorizontalScroll.Position(message: ["a", "b"]))
        XCTAssertEqual(EmailHorizontalScroll.Position(message: [NSNumber(value: 1), NSNumber(value: 600), NSNumber(value: 500)]),
                       EmailHorizontalScroll.Position(left: 1, width: 600, client: 500))
    }
}

/// The bar on a real email view, hosted in a scrolling pane in a window as the conversation hosts it.
@MainActor
final class PinnedHorizontalScrollerTests: XCTestCase {
    private var window: NSWindow!
    private var pane: NSScrollView!
    private var web: PaneScrollingWebView!
    private var coordinator: EmailWebView.Coordinator!

    /// A 600px-wide email like the Bilt notice, 1200pt tall, in a 500 x 400 pane.
    override func setUp() async throws {
        coordinator = EmailWebView.Coordinator(height: .constant(1200))
        web = PaneScrollingWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 1200),
                                   configuration: EmailWebView.makeConfiguration(handler: coordinator))
        web.navigationDelegate = coordinator
        let document = FlippedView(frame: web.frame)
        document.addSubview(web)
        pane = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 400))
        pane.documentView = document
        window = NSWindow(contentRect: pane.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = pane
        let html = "<table width=\"100%\" style=\"width:600px\"><tr><td style=\"height:1150px\">Bilt</td></tr></table>"
        coordinator.load(web, html: html, imagePolicy: .embeddedOnly)
        for _ in 0..<300 where !web.position.overflows { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(web.position.overflows, "the page never reported that it is wider than the view")
        // Let the load's own measurements (didFinish, the first resize) land: each reads the position
        // too, and one arriving after a test's scroll would pass that test without the scroll listener.
        try await Task.sleep(for: .milliseconds(500))
    }

    override func tearDown() async throws { window.close() }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

    private func scrollPane(to y: CGFloat) {
        pane.contentView.scroll(to: NSPoint(x: 0, y: y))
        pane.reflectScrolledClipView(pane.contentView)
    }

    private func pageLeft() async throws -> Double {
        let v = try await web.evaluateJavaScript(EmailHorizontalScroll.read, in: nil,
                                                 contentWorld: .world(name: EmailWebView.worldName))
        return try XCTUnwrap(EmailHorizontalScroll.Position(message: v as Any)).left
    }

    func testTheBarIsPinnedToThePaneBottomWhileReadingTheTop() throws {
        scrollPane(to: 0)
        let bar = try XCTUnwrap(web.pinnedScroller)
        let strip = try XCTUnwrap(web.pinnedStrip)
        XCTAssertFalse(strip.isHidden)
        XCTAssertEqual(strip.frame.maxY, web.visibleRect.maxY, accuracy: 0.5, "on the pane's bottom edge")
        XCTAssertEqual(strip.frame.width, 500)
        XCTAssertEqual(bar.frame, strip.bounds)
        XCTAssertTrue(strip.isOpaque, "the email must not show through the bar (overlay scroll bars draw only a knob)")
        XCTAssertEqual(PinnedScrollerStrip.fill.alphaComponent, 1)
        XCTAssertTrue(web.pinnedBarContains(NSPoint(x: 250, y: strip.frame.midY)), "over the bar: no text cursor")
        XCTAssertFalse(web.pinnedBarContains(NSPoint(x: 250, y: strip.frame.minY - 20)))
        let knob = bar.rect(for: .knob)
        XCTAssertGreaterThan(knob.width, knob.height, "a horizontal bar: its knob runs along the pane")
        XCTAssertEqual(bar.knobProportion, CGFloat(web.position.client / web.position.width), accuracy: 0.01)
    }

    func testTheBarFollowsThePaneAndStepsAsideAtTheEmailsEnd() throws {
        scrollPane(to: 300)
        let strip = try XCTUnwrap(web.pinnedStrip)
        XCTAssertEqual(strip.frame.maxY, 700, accuracy: 0.5, "moved with the pane: 300 scrolled + 400 tall")
        scrollPane(to: 800)
        XCTAssertTrue(strip.isHidden, "the email's own bar is in view at its bottom")
        XCTAssertFalse(web.pinnedBarContains(NSPoint(x: 250, y: 1190)), "a hidden bar takes no pointer")
    }

    func testTheBarScrollsTheEmail() async throws {
        scrollPane(to: 0)
        web.moveFromPinnedBar(to: web.position.left(forKnob: 1))
        var left = 0.0
        for _ in 0..<100 { left = try await pageLeft(); if left > 0 { break }; try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(left, web.position.range, accuracy: 1, "the email scrolled to its right edge")
    }

    func testScrollingTheEmailMovesTheKnob() async throws {
        scrollPane(to: 0)
        _ = try await web.evaluateJavaScript(EmailHorizontalScroll.scrollTo(50), in: nil,
                                             contentWorld: .world(name: EmailWebView.worldName))
        for _ in 0..<100 where web.position.left == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let bar = try XCTUnwrap(web.pinnedScroller)
        XCTAssertEqual(bar.doubleValue, 50 / web.position.range, accuracy: 0.02)
    }
}

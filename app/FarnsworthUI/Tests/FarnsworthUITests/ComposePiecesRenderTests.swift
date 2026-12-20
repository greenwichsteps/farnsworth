import XCTest
import SwiftUI
@testable import FarnsworthUI

/// Pictures of GRE-532's suggestion list and GRE-551's quote bar for a human to look at, written only
/// when `FW_RENDER_DIR` is set. What they must satisfy is asserted elsewhere
/// (`RecipientSuggestionListTests`, `BlockQuoteTests`); the one assertion here is that the list is
/// as wide as its longest row, measured on the rendered view.
@MainActor
final class ComposePiecesRenderTests: XCTestCase {
    private func write(_ view: NSView, _ name: String) throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else { return }
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
    }

    func testTheSuggestionListIsAsWideAsItsLongestRow() throws {
        let items = [
            RecipientSuggestion(completion: "a", title: "Avery Quinn", detail: "avery@example.com"),
            RecipientSuggestion(completion: "b", title: "Accounts Payable, Northwind Shipping",
                                detail: "accounts-payable.invoices@northwind-shipping.example.com"),
            RecipientSuggestion(completion: "c", title: "al@example.org", detail: nil),
        ]
        for (name, palette, look) in [("light", Palette.light, NSAppearance.Name.aqua), ("dark", Palette.dark, .darkAqua)] {
            let host = NSHostingView(rootView: SuggestionList(items: items, highlighted: 1, palette: palette) { _ in })
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let longest = NSHostingView(rootView: HStack(spacing: Space.s2) {
                Text(items[1].title); Text(items[1].detail!)
            }.font(DSFont.sans(FontSize.sm)).fixedSize()).fittingSize.width
            XCTAssertGreaterThanOrEqual(host.fittingSize.width, longest, "a row is cut short")
            try write(host, "suggestions-\(name).png")
        }
    }

    func testTheOwnQuoteBar() throws {
        let tv = QuoteTextView(usingTextLayoutManager: false)
        tv.isRichText = true
        tv.appearance = NSAppearance(named: .aqua)
        tv.frame = NSRect(x: 0, y: 0, width: 420, height: 160)
        tv.textContainerInset = NSSize(width: 12, height: 12)
        tv.textStorage?.setAttributedString(NSAttributedString(
            string: "Thanks, see below.\nThe quoted paragraph the sender chose to set apart, long enough to wrap onto a second line.\nAnd my answer.",
            attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        tv.setSelectedRange(NSRange(location: 20, length: 10))
        tv.toggleBlockQuote()
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        try write(tv, "own-quote-bar.png")
    }
}

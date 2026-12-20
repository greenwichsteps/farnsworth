import XCTest
import AppKit
@testable import FarnsworthUI

@MainActor
final class QuoteDisplayTests: XCTestCase {
    private func quote(_ plain: String) -> NSAttributedString {
        let body = NSMutableAttributedString(string: "typed")
        body.append(ComposeModel.quote(sender: "Ada", date: nil, plain: plain))
        return body
    }

    func testMarkerRangesAreTheMarkersOfQuotedLinesOnly() {
        let body = quote("one\n> older")
        let ns = body.string as NSString
        let ranges = QuoteDisplay.markerRanges(in: body)
        XCTAssertEqual(ranges.map { ns.substring(with: $0) }, ["> ", "> "])   // "> one", "> > older": one level each
        XCTAssertFalse(ranges.contains { $0.location < ns.range(of: "wrote:").location })
    }

    func testABodyWithNoQuoteHasNoMarkers() {
        XCTAssertEqual(QuoteDisplay.markerRanges(in: NSAttributedString(string: "> not a quote")), [])
    }

    /// Display never touches the string: an untouched reply must stay not dirty.
    func testApplyingTheLookLeavesTheStringAlone() {
        let tv = QuoteTextView(usingTextLayoutManager: false)
        let body = quote("one")
        tv.textStorage?.setAttributedString(body)
        QuoteDisplay.apply(to: tv, palette: .dark, folded: false)
        XCTAssertEqual(tv.string, body.string)
        let marker = QuoteDisplay.markerRanges(in: body)[0]
        let color = tv.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: marker.location,
                                                          effectiveRange: nil) as? NSColor
        XCTAssertEqual(color, .clear, "the > was left visible")
    }

    /// GRE-568 (live 2026-11-06): a line the user writes INSIDE the quote, without "> ", is their own
    /// inline answer, sent outside the blockquote. It was drawn in the quote's muted colour, so the
    /// answer read as quoted text while being written. Only the attribution and quoted lines are muted.
    func testAnInlineAnswerIsNotMutedButTheQuoteIs() {
        let tv = QuoteTextView(usingTextLayoutManager: false)
        let body = NSMutableAttributedString(attributedString: quote("first line\nsecond line"))
        let ns = body.string as NSString
        let afterFirst = ns.range(of: "first line").location + ("first line\n" as NSString).length
        body.insert(NSAttributedString(string: "my answer\n"), at: afterFirst)
        tv.textStorage?.setAttributedString(body)
        QuoteDisplay.apply(to: tv, palette: .dark, folded: false)
        let text = tv.string as NSString
        func color(at word: String) -> NSColor? {
            tv.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: text.range(of: word).location,
                                                 effectiveRange: nil) as? NSColor
        }
        let muted = QuoteDisplay.mutedColor(.dark)
        XCTAssertNil(color(at: "my answer"), "the user's own inline answer must keep the body colour")
        XCTAssertEqual(color(at: "wrote:"), muted, "the attribution stays muted")
        XCTAssertEqual(color(at: "first line"), muted)
        XCTAssertEqual(color(at: "second line"), muted)
        XCTAssertNil(color(at: "typed"), "text above the quote is never muted")
    }

    /// GRE-569 (live 2026-11-06): undoing a Backspace at a quoted line's start restores the hidden "> "
    /// and SELECTS it, and selected text is drawn in the selection's colour, so the marker showed. A
    /// selection inside a marker becomes the caret after it; a selection reaching past one is left alone.
    func testASelectionInsideAMarkerBecomesTheCaretAfterIt() {
        let body = quote("one\ntwo")
        let marker = QuoteDisplay.markerRanges(in: body)[1]
        let after = NSRange(location: marker.location + marker.length, length: 0)
        XCTAssertEqual(QuoteDisplay.skipMarkers(marker, from: after, in: body), after)
        let wider = NSRange(location: marker.location, length: marker.length + 2)
        XCTAssertEqual(QuoteDisplay.skipMarkers(wider, from: after, in: body), wider, "a real selection stays")
    }

    /// GRE-570 (live 2026-11-06): folding hid the quote's glyphs but its spelling underline was still
    /// drawn. Folding clears the spelling marks in the quote, and none are added there while folded.
    func testAFoldedQuoteKeepsNoSpellingMarks() {
        let tv = QuoteTextView(usingTextLayoutManager: false)
        tv.textStorage?.setAttributedString(quote("speling mistake"))
        let at = (tv.string as NSString).range(of: "speling")
        let lm = tv.layoutManager!
        lm.addTemporaryAttribute(.spellingState, value: NSAttributedString.SpellingState.spelling.rawValue,
                                 forCharacterRange: at)
        let other = NSAttributedString.Key("NSAutocorrectionMark")   // stands in for AppKit's unpublished keys
        lm.addTemporaryAttribute(other, value: 1, forCharacterRange: at)
        QuoteDisplay.apply(to: tv, palette: .dark, folded: true)
        XCTAssertNil(lm.temporaryAttribute(other, atCharacterIndex: at.location, effectiveRange: nil),
                     "folding clears every mark, not only spelling")
        XCTAssertEqual(lm.temporaryAttribute(.foregroundColor, atCharacterIndex: at.location, effectiveRange: nil) as? NSColor,
                       QuoteDisplay.mutedColor(.dark), "the muting is put back")
        XCTAssertNil(lm.temporaryAttribute(.spellingState, atCharacterIndex: at.location, effectiveRange: nil),
                     "folding must clear the hidden text's spelling mark")
        tv.setSpellingState(NSAttributedString.SpellingState.spelling.rawValue, range: at)
        XCTAssertNil(lm.temporaryAttribute(.spellingState, atCharacterIndex: at.location, effectiveRange: nil),
                     "no spelling mark is added inside a folded quote")
        let typed = (tv.string as NSString).range(of: "typed")
        tv.setSpellingState(NSAttributedString.SpellingState.spelling.rawValue, range: typed)
        XCTAssertNotNil(lm.temporaryAttribute(.spellingState, atCharacterIndex: typed.location, effectiveRange: nil),
                        "the user's own text above the quote is still checked")
    }

    func testReturnOnAQuotedLineContinuesTheQuote() {
        let body = quote("one")
        let end = (body.string as NSString).length
        XCTAssertEqual(QuoteDisplay.continuation(at: end, in: body), .continueQuote)
    }

    func testReturnOnAnEmptyQuotedLineLeavesTheQuote() {
        let body = NSMutableAttributedString(attributedString: quote("one"))
        body.append(NSAttributedString(string: "\n> ", attributes: [.fwQuote: true]))
        let end = (body.string as NSString).length
        guard case .leaveQuote(let r)? = QuoteDisplay.continuation(at: end, in: body) else { return XCTFail() }
        XCTAssertEqual((body.string as NSString).substring(with: r), "> ")
    }

    func testReturnOutsideTheQuoteIsNotOurs() {
        XCTAssertNil(QuoteDisplay.continuation(at: 2, in: quote("one")))
    }

    /// The caret never rests inside a hidden "> " (spec §1): moving forward it lands after the marker,
    /// moving back it lands at the end of the line above.
    func testTheCaretSkipsHiddenMarkers() {
        let body = quote("one\ntwo")
        let markers = QuoteDisplay.markerRanges(in: body)
        let second = markers[1]
        let forward = QuoteDisplay.skipMarkers(NSRange(location: second.location, length: 0),
                                               from: NSRange(location: second.location - 1, length: 0), in: body)
        XCTAssertEqual(forward.location, second.location + second.length)
        let back = QuoteDisplay.skipMarkers(NSRange(location: second.location + 1, length: 0),
                                            from: NSRange(location: second.location + 2, length: 0), in: body)
        XCTAssertEqual(back.location, second.location - 1)
        let outside = NSRange(location: 1, length: 0)
        XCTAssertEqual(QuoteDisplay.skipMarkers(outside, from: outside, in: body), outside)
    }
}

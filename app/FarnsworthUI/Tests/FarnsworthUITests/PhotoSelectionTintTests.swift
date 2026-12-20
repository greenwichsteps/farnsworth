import XCTest
import AppKit
@testable import FarnsworthUI

/// A selected photo in the compose text shows it is selected (live check, 2026-11-04: it did not
/// change at all). The selection is painted behind the text, and an opaque photo covers it.
@MainActor
final class PhotoSelectionTintTests: XCTestCase {
    override func setUp() { PhotoOriginals.directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    private func render(selecting range: NSRange) throws -> (NSColor, NSColor) {
        let tv = QuoteTextView(usingTextLayoutManager: false)
        tv.isRichText = true
        tv.isEditable = true
        tv.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        tv.textContainerInset = .zero
        tv.textStorage?.setAttributedString(NSAttributedString(string: "Hello\n"))
        let photo = try XCTUnwrap(InlinePhoto(data: TestImages.data(100, 100), filename: "a.png", size: .actual))
        XCTAssertTrue(tv.insertPhotos([photo], replacing: NSRange(location: 6, length: 0)))
        tv.setSelectedRange(range)
        let window = NSWindow(contentRect: tv.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = tv
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        let glyph = tv.layoutManager!.glyphIndexForCharacter(at: 6)
        let box = tv.layoutManager!.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: tv.textContainer!)
            .offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)
        XCTAssertGreaterThan(box.width, 50, "the photo was laid out")
        let rep = try XCTUnwrap(tv.bitmapImageRepForCachingDisplay(in: tv.bounds))
        tv.cacheDisplay(in: tv.bounds, to: rep)
        let scale = CGFloat(rep.pixelsWide) / tv.bounds.width
        // Flipped view: the bitmap's rows run top-down like the view's.
        let center = try XCTUnwrap(rep.colorAt(x: Int(box.midX * scale), y: Int(box.midY * scale)))
        let text = try XCTUnwrap(rep.colorAt(x: 1, y: 1))
        withExtendedLifetime(window) {}
        return (center, text)
    }

    func testASelectedPhotoIsTinted() throws {
        let (plain, _) = try render(selecting: NSRange(location: 0, length: 0))
        let (selected, _) = try render(selecting: NSRange(location: 6, length: 1))
        let a = try XCTUnwrap(plain.usingColorSpace(.deviceRGB)), b = try XCTUnwrap(selected.usingColorSpace(.deviceRGB))
        let difference = abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent)
            + abs(a.blueComponent - b.blueComponent)
        XCTAssertGreaterThan(difference, 0.1, "a selected photo looks exactly like an unselected one: \(a) vs \(b)")
    }

    func testASelectionBesideThePhotoLeavesItAlone() throws {
        let (plain, _) = try render(selecting: NSRange(location: 0, length: 0))
        let (beside, _) = try render(selecting: NSRange(location: 0, length: 5))
        XCTAssertEqual(plain.usingColorSpace(.deviceRGB), beside.usingColorSpace(.deviceRGB))
    }
}

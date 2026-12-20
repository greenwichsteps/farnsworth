import XCTest
import AppKit
import UniformTypeIdentifiers
@testable import FarnsworthUI

/// GRE-516 (founder request, 2026-09-28): every attachment showed one generic glyph, a `doc` in compose
/// and a paperclip in the reading pane. Each now shows the system's own icon for its type, which is
/// what Mail and another Mac mail app show and needs no icon table to keep up to date.
final class FileTypeIconTests: XCTestCase {
    func testTheTypeComesFromTheExtensionThenTheMIMETypeThenAGenericFile() {
        XCTAssertEqual(FileType.type(filename: "Invoice-2178.pdf", mimeType: "application/octet-stream"), .pdf,
                       "the extension wins over a vague MIME type")
        XCTAssertTrue(FileType.type(filename: "Q3 numbers.xlsx", mimeType: nil).conforms(to: .spreadsheet))
        XCTAssertEqual(FileType.type(filename: "scan", mimeType: "application/pdf"), .pdf,
                       "no extension: the MIME type decides")
        XCTAssertEqual(FileType.type(filename: "thing.zzqq", mimeType: nil), .data,
                       "an extension the system does not know is a generic file, not a made-up type")
        XCTAssertEqual(FileType.type(filename: "thing", mimeType: "application/x-zzqq-unknown"), .data)
    }

    /// VoiceOver names the type, as the issue asks ("PDF, Alex Sample - FD.pdf, 64 KB").
    func testTheTypeHasASpokenName() {
        XCTAssertFalse(FileType.spokenName(filename: "a.pdf", mimeType: nil).isEmpty)
        XCTAssertNotEqual(FileType.spokenName(filename: "a.pdf", mimeType: nil),
                          FileType.spokenName(filename: "a.zzqq", mimeType: nil))
    }

    /// Distinct icons for distinct types, and one shared fallback: the whole point of the change.
    @MainActor
    func testAPdfASpreadsheetAndAnUnknownFileGetDistinctIcons() {
        // The icon DRAWN at one size, not `tiffRepresentation`: an icon's representations load lazily, so
        // two calls for the same generic icon could serialize to different bytes (30.6 MB vs 27.0 MB on
        // the CI mini, 2026-11-09) while looking identical.
        func png(_ filename: String) -> Data? {
            let image = FileType.icon(filename: filename, mimeType: nil)
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
            NSGraphicsContext.restoreGraphicsState()
            return rep.representation(using: .png, properties: [:])
        }
        let pdf = png("a.pdf"), sheet = png("b.xlsx"), unknown = png("c.zzqq"), unknown2 = png("d.qqzz")
        XCTAssertNotNil(pdf)
        XCTAssertNotEqual(pdf, sheet)
        XCTAssertNotEqual(pdf, unknown)
        XCTAssertEqual(unknown, unknown2, "every unknown type shares the generic document icon")
    }
}

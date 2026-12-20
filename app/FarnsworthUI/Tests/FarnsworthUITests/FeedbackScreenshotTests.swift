import XCTest
import AppKit
import ImageIO
@testable import FarnsworthUI

/// GRE-580: a chosen picture goes as it is when it fits, is re-encoded as JPEG when it does not, and
/// anything that is not a PNG or JPEG is refused before it reaches the Worker (which checks again).
final class FeedbackScreenshotTests: XCTestCase {
    private func png(width: Int, height: Int, noisy: Bool) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        let bytes = rep.bitmapData!
        var seed: UInt64 = 0x580
        for i in 0..<(rep.bytesPerRow * height) {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            bytes[i] = noisy ? UInt8(truncatingIfNeeded: seed >> 33) : 200
        }
        return rep.representation(using: .png, properties: [:])!
    }

    func testASmallPNGStaysAPNGOfTheSameSize() throws {
        let data = png(width: 40, height: 30, noisy: false)
        let shot = try FeedbackScreenshot.prepare(data).get()
        XCTAssertEqual(shot.type, .png)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: shot.data))
        XCTAssertEqual(rep.pixelsWide, 40)
        XCTAssertEqual(rep.pixelsHigh, 30)
    }

    private func properties(_ data: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    private func encode(_ data: Data, as type: CFString, properties: [CFString: Any]) throws -> Data {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, type, 1, nil))
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    /// Review I2: a photo's location never leaves, even when the picture is small enough to go as it is.
    func testAJPEGLosesItsGPSAndEXIF() throws {
        let jpeg = try encode(png(width: 40, height: 30, noisy: false), as: "public.jpeg" as CFString, properties: [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.76, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "secret comment"],
        ])
        XCTAssertNotNil(try properties(jpeg)[kCGImagePropertyGPSDictionary], "the fixture carries GPS")
        let shot = try FeedbackScreenshot.prepare(jpeg).get()
        XCTAssertEqual(shot.type, .jpeg)
        let out = try properties(shot.data)
        XCTAssertNil(out[kCGImagePropertyGPSDictionary])
        let exif = out[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertNil(exif?[kCGImagePropertyExifUserComment])
    }

    func testAPNGLosesItsTextChunks() throws {
        let tagged = try encode(png(width: 40, height: 30, noisy: false), as: "public.png" as CFString, properties: [
            kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: "secret description",
                                            kCGImagePropertyPNGAuthor: "Lee"],
        ])
        XCTAssertNotNil(String(data: tagged, encoding: .isoLatin1)?.range(of: "secret description"), "the fixture carries text")
        let shot = try FeedbackScreenshot.prepare(tagged).get()
        XCTAssertEqual(shot.type, .png)
        let text = try XCTUnwrap(String(data: shot.data, encoding: .isoLatin1))
        XCTAssertNil(text.range(of: "secret description"))
        XCTAssertNil(text.range(of: "Lee"))
    }

    func testTheOrientationIsAppliedToThePixels() throws {
        let rotated = try encode(png(width: 40, height: 30, noisy: false), as: "public.jpeg" as CFString,
                                 properties: [kCGImagePropertyOrientation: 6])
        let shot = try FeedbackScreenshot.prepare(rotated).get()
        let out = try properties(shot.data)
        XCTAssertEqual(out[kCGImagePropertyPixelWidth] as? Int, 30)
        XCTAssertEqual(out[kCGImagePropertyPixelHeight] as? Int, 40)
        XCTAssertNotEqual(out[kCGImagePropertyOrientation] as? Int, 6)
    }

    func testAJPEGIsRecognisedByItsBytes() throws {
        let rep = NSBitmapImageRep(data: png(width: 40, height: 30, noisy: false))!
        let jpeg = rep.representation(using: .jpeg, properties: [:])!
        XCTAssertEqual(try FeedbackScreenshot.prepare(jpeg).get().type, .jpeg)
    }

    func testAnOversizedPictureIsReEncodedToFit() throws {
        let big = png(width: 1400, height: 1100, noisy: true)
        XCTAssertGreaterThan(big.count, FeedbackScreenshot.maxBytes)
        let shot = try FeedbackScreenshot.prepare(big).get()
        XCTAssertEqual(shot.type, .jpeg)
        XCTAssertLessThanOrEqual(shot.data.count, FeedbackScreenshot.maxBytes)
        XCTAssertEqual(Array(shot.data.prefix(3)), [0xFF, 0xD8, 0xFF])
    }

    func testOneThatCannotBeMadeSmallEnoughIsRefused() {
        let data = png(width: 200, height: 200, noisy: true)
        XCTAssertEqual(FeedbackScreenshot.prepare(data, maxBytes: 100), .failure(.tooLarge))
    }

    func testAnythingElseIsRefused() {
        XCTAssertEqual(FeedbackScreenshot.prepare(Data("GIF89a......".utf8)), .failure(.notAnImage))
        XCTAssertEqual(FeedbackScreenshot.prepare(Data()), .failure(.notAnImage))
        // PNG or JPEG magic bytes over garbage: it cannot be decoded, so it is not sent at all.
        var fake = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        fake.append(Data(repeating: 7, count: 300))
        XCTAssertEqual(FeedbackScreenshot.prepare(fake), .failure(.notAnImage))
        XCTAssertEqual(FeedbackScreenshot.prepare(Data([0xFF, 0xD8, 0xFF, 0])), .failure(.notAnImage))
    }

    func testTheCapMatchesTheWorkers() {
        XCTAssertEqual(FeedbackScreenshot.maxBytes, 1_500_000)
    }
}

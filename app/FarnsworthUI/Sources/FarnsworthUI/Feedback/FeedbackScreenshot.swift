import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A picture the tester chose for a report (GRE-580). PNG or JPEG only, judged by its bytes, never its
/// name. EVERY picture is decoded and written again (review I2), so nothing but pixels leaves: no EXIF,
/// no GPS, no PNG text chunks, no camera or software tags; the orientation is applied to the pixels.
/// A PNG stays a PNG and a JPEG a JPEG; one still over the cap becomes a JPEG with its long edge at most
/// 2,560 px (quality 0.8, then 0.6). The cap is the Worker's: a row has to stay under D1's 2 MB limit.
enum FeedbackScreenshot {
    static let maxBytes = 1_500_000

    enum Refusal: Error, Equatable { case notAnImage, tooLarge }

    static func kind(of data: Data) -> FeedbackReport.Screenshot.Kind? {
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        if data.count >= png.count, Array(data.prefix(png.count)) == png { return .png }
        if data.count >= 3, Array(data.prefix(3)) == [0xFF, 0xD8, 0xFF] { return .jpeg }
        return nil
    }

    static func prepare(_ data: Data, maxBytes: Int = maxBytes) -> Result<FeedbackReport.Screenshot, Refusal> {
        guard let kind = kind(of: data),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              let full = pixels(source, maxPixelSize: max(width, height))
        else { return .failure(.notAnImage) }

        // Same type, same size, metadata gone.
        if let clean = encode(full, as: kind == .png ? .png : .jpeg, quality: 0.9), clean.count <= maxBytes {
            return .success(.init(type: kind, data: clean))
        }
        guard let smaller = pixels(source, maxPixelSize: min(max(width, height), 2_560)) else {
            return .failure(.notAnImage)
        }
        for quality in [0.8, 0.6] {
            if let jpeg = encode(smaller, as: .jpeg, quality: quality), jpeg.count <= maxBytes {
                return .success(.init(type: .jpeg, data: jpeg))
            }
        }
        return .failure(.tooLarge)
    }

    /// The decoded pixels with the orientation applied, carrying no metadata of their own.
    private static func pixels(_ source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary)
    }

    /// Written with no properties but the compression quality, so no metadata is added back.
    private static func encode(_ image: CGImage, as type: UTType, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        let options: [CFString: Any] = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: quality] : [:]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}

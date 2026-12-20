import AppKit
import ImageIO
import UniformTypeIdentifiers

/// How large a photo inside the text is sent (GRE-546): Apple Mail's Image Size choices. The size is
/// of the LONGEST side, in pixels; Actual Size sends the photo as it came.
public enum PhotoSize: String, CaseIterable, Identifiable, Sendable {
    case small, medium, large, actual
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .small: "Small"
        case .medium: "Medium"
        case .large: "Large"
        case .actual: "Actual Size"
        }
    }
    var maxPixels: Int? {
        switch self {
        case .small: 320
        case .medium: 640
        case .large: 1280
        case .actual: nil
        }
    }
    /// What a newly inserted photo is sent at: a phone photo at Actual Size is 3 to 5 MB, and Large is
    /// sharp on any screen a message is read on.
    public static let inserted: PhotoSize = .large
}

/// A photo shown inside the message text (GRE-546), with what it is sent as.
///
/// Held by the editor's text itself, on an `InlinePhotoAttachment` at the photo's place, so the text
/// is the one owner of which photos the message has and where: deleting the character deletes the
/// photo from what is sent, and undo brings it back.
public struct InlinePhoto: Sendable, Equatable {
    /// The `cid:` the HTML names it by. Always this app's own form (`newContentID`), so nothing a
    /// received message carried reaches an attribute or a header.
    public let contentID: String
    /// As inserted, so a later size change starts from the full picture rather than a shrunk one.
    let original: Data
    let originalFilename: String
    public let size: PhotoSize
    /// What is sent, at `size`: re-encoded when shrunk, or when the format is one mail clients do not
    /// all show (HEIC, TIFF), otherwise the original bytes.
    public let data: Data
    public let mimeType: String
    public let filename: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// The original's own size, upright: how large this photo can be made.
    let originalPixelWidth: Int
    let originalPixelHeight: Int

    static func newContentID() -> String { "\(UUID().uuidString.lowercased())@farnsworth" }

    /// Nil when `data` is not an image ImageIO can read.
    public init?(data: Data, filename: String, size: PhotoSize = .inserted, contentID: String? = nil) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0
        else { return nil }
        let type = (CGImageSourceGetType(source) as String?).flatMap { UTType($0) }
        // EXIF orientation 5-8 is a quarter turn: the picture as seen is h x w.
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        let (seenW, seenH) = orientation >= 5 ? (h, w) : (w, h)
        let webSafe = [UTType.jpeg, .png, .gif].contains { type?.conforms(to: $0) == true }
        let longest = max(seenW, seenH)
        let needsShrink = size.maxPixels.map { longest > $0 } ?? false
        self.contentID = contentID ?? Self.newContentID()
        self.original = data
        self.originalFilename = filename
        self.originalPixelWidth = seenW; self.originalPixelHeight = seenH
        self.size = size
        // A location in the photo never goes to the recipients (GRE-594): sent as is, a GPS-tagged
        // JPEG at Actual Size told them where it was taken. Its metadata is rewritten without the
        // location, the pixels untouched; if that fails, the re-encode below drops all metadata.
        let hasLocation = props[kCGImagePropertyGPSDictionary] != nil
        let asIs = hasLocation ? Self.withoutLocation(source, type: type) : data
        if webSafe, !needsShrink, orientation == 1, let asIs {
            self.data = asIs
            self.mimeType = type?.preferredMIMEType ?? "image/jpeg"
            self.filename = filename
            self.pixelWidth = seenW; self.pixelHeight = seenH
            return
        }
        // Shrunk (or turned upright, or made JPEG/PNG) by ImageIO's thumbnailer, which applies the
        // EXIF orientation so the photo is never sent sideways.
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: needsShrink ? size.maxPixels! : longest]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else { return nil }
        let alpha = ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let outType: UTType = alpha ? .png : .jpeg
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, outType.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, (alpha ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.85]) as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        self.data = out as Data
        self.mimeType = outType.preferredMIMEType ?? "image/jpeg"
        let base = (filename as NSString).deletingPathExtension
        self.filename = (base.isEmpty ? "image" : base) + (alpha ? ".png" : ".jpg")
        self.pixelWidth = image.width; self.pixelHeight = image.height
    }

    /// The image's own bytes with its GPS metadata left out, pixels untouched; nil if ImageIO cannot.
    static func withoutLocation(_ source: CGImageSource, type: UTType?) -> Data? {
        guard let type else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageMetadataShouldExcludeGPS: true]
        var error: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dest, source, opts as CFDictionary, &error) else { return nil }
        // Proved, not assumed: what comes back must read as an image with no location.
        guard let check = CGImageSourceCreateWithData(out, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(check, 0, nil) as? [CFString: Any],
              props[kCGImagePropertyGPSDictionary] == nil else { return nil }
        return out as Data
    }

    /// The same photo at another size, from the original, keeping its place (`contentID`).
    public func resized(to newSize: PhotoSize) -> InlinePhoto? {
        newSize == size ? self : InlinePhoto(data: original, filename: originalFilename, size: newSize, contentID: contentID)
    }

    /// The same picture as a photo of its own (a copy pasted beside it), at the same size, under a new
    /// Content-ID. From the original, which this photo already holds.
    func copiedAsNewPhoto() -> InlinePhoto? {
        InlinePhoto(data: original, filename: originalFilename, size: size, contentID: Self.newContentID())
    }

    /// As an attachment of the outgoing message: inline, named by `contentID`.
    var asAttachment: ComposeAttachment {
        ComposeAttachment(filename: filename, mimeType: mimeType, data: data, contentID: contentID)
    }
}

/// The editor's character for a photo inside the text (GRE-546). Draws the photo scaled down to fit
/// the editor's width; `inline` is what is sent.
final class InlinePhotoAttachment: NSTextAttachment {
    let inline: InlinePhoto

    init(_ inline: InlinePhoto) {
        self.inline = inline
        super.init(data: nil, ofType: nil)
        image = NSImage(data: inline.data)
    }

    required init?(coder: NSCoder) { nil }

    /// Its natural size in points (one pixel each, as a mail client shows it), never wider than the line.
    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: NSRect,
                                   glyphPosition position: CGPoint, characterIndex charIndex: Int) -> NSRect {
        let w = CGFloat(inline.pixelWidth), h = CGFloat(inline.pixelHeight)
        let padding = textContainer?.lineFragmentPadding ?? 0
        let room = lineFrag.width > 0 ? lineFrag.width - 2 * padding : w
        let scale = min(1, max(1, room) / w)
        return NSRect(x: 0, y: 0, width: (w * scale).rounded(), height: (h * scale).rounded())
    }

    /// The text holding `inline` as one character, carrying `attributes` (the typing font, so the line
    /// around it keeps its size).
    static func string(for inline: InlinePhoto, attributes: [NSAttributedString.Key: Any] = [:]) -> NSAttributedString {
        let s = NSMutableAttributedString(attachment: InlinePhotoAttachment(inline))
        if !attributes.isEmpty {
            var attrs = attributes
            attrs[.attachment] = nil
            s.addAttributes(attrs, range: NSRange(location: 0, length: s.length))
        }
        return s
    }
}

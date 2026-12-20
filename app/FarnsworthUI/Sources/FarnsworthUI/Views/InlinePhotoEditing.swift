import AppKit
import UniformTypeIdentifiers

/// Putting photos into the text and changing their size (GRE-546): one implementation for the
/// toolbar, paste, a drop and the right-click menu, each an ordinary undoable edit of the text view,
/// so the model hears about it through `textDidChange` like any keystroke.
extension NSTextView {
    /// `photos` in place of `range`, one per line when there are several, the caret after them.
    @discardableResult
    func insertPhotos(_ photos: [InlinePhoto], replacing range: NSRange) -> Bool {
        guard isEditable, !photos.isEmpty, let storage = textStorage else { return false }
        var attributes = typingAttributes
        attributes[.attachment] = nil
        let inserted = NSMutableAttributedString()
        for (i, photo) in photos.enumerated() {
            if i > 0 { inserted.append(NSAttributedString(string: "\n", attributes: attributes)) }
            inserted.append(InlinePhotoAttachment.string(for: photo, attributes: attributes))
        }
        guard shouldChangeText(in: range, replacementString: inserted.string) else { return false }
        storage.replaceCharacters(in: range, with: inserted)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + inserted.length, length: 0))
        return true
    }

    /// Each photo in `range`, with its one-character range.
    func photos(in range: NSRange) -> [(range: NSRange, photo: InlinePhoto)] {
        guard let storage = textStorage else { return [] }
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: storage.length))
        var out: [(NSRange, InlinePhoto)] = []
        storage.enumerateAttribute(.attachment, in: clamped) { value, run, _ in
            guard let photo = (value as? InlinePhotoAttachment)?.inline else { return }
            for i in 0..<run.length { out.append((NSRange(location: run.location + i, length: 1), photo)) }
        }
        return out
    }

    /// Every photo the selection holds at `size`, and only those (founder, 2026-11-03: Apple Mail's
    /// whole-message Image Size was unintuitive).
    func resizePhotos(to size: PhotoSize) {
        guard isEditable, let storage = textStorage else { return }
        let targets = photos(in: selectedRange())
        var changed = false
        for (range, photo) in targets.reversed() where photo.size != size {
            guard let resized = photo.resizedNoting(to: size), shouldChangeText(in: range, replacementString: nil) else { continue }
            storage.addAttribute(.attachment, value: InlinePhotoAttachment(resized), range: range)
            changed = true
        }
        if changed { didChangeText() }
    }

    /// The photo drawn under `point` (in this view's coordinates), if any.
    func photo(at point: NSPoint) -> (range: NSRange, photo: InlinePhoto)? {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let p = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        var fraction: CGFloat = 0
        let glyph = lm.glyphIndex(for: p, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        guard lm.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: tc).contains(p) else { return nil }
        let char = lm.characterIndexForGlyph(at: glyph)
        guard char < storage.length,
              let photo = (storage.attribute(.attachment, at: char, effectiveRange: nil) as? InlinePhotoAttachment)?.inline
        else { return nil }
        return (NSRange(location: char, length: 1), photo)
    }
}

/// Reading photos off a pasteboard or out of files (GRE-546).
enum PhotoSource {
    static func isImageFile(_ url: URL) -> Bool {
        url.isFileURL && (UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false)
    }

    /// A photo from a file, or nil when it does not read as one.
    static func photo(at url: URL) -> InlinePhoto? {
        guard isImageFile(url), let data = try? Data(contentsOf: url) else { return nil }
        return InlinePhoto.inserted(data: data, filename: url.lastPathComponent)
    }

    static func fileURLs(_ pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    /// The photos a paste should insert, or nil when it is not a photo paste: files that are ALL
    /// images, or image data with no text beside it (a copied web page carries both, and its text is
    /// what was meant).
    static func photos(from pasteboard: NSPasteboard) -> [InlinePhoto]? {
        let urls = fileURLs(pasteboard)
        if !urls.isEmpty {
            guard urls.allSatisfy(isImageFile) else { return nil }
            let photos = urls.compactMap(photo(at:))
            return photos.isEmpty ? nil : photos
        }
        guard pasteboard.string(forType: .string) == nil else { return nil }
        let types: [(NSPasteboard.PasteboardType, String)] = [(.png, "png"), (NSPasteboard.PasteboardType(UTType.jpeg.identifier), "jpg"),
                                                             (NSPasteboard.PasteboardType(UTType.heic.identifier), "heic"), (.tiff, "tiff")]
        for (type, ext) in types {
            if let data = pasteboard.data(forType: type), let photo = InlinePhoto.inserted(data: data, filename: "image.\(ext)") {
                return [photo]
            }
        }
        return nil
    }
}

/// The photo the editor's selection is on, observed by the formatting bar (GRE-546).
@Observable @MainActor
final class PhotoSelection {
    var photo: InlinePhoto?

    /// The one photo the selection holds, or nil (none, or several).
    func update(from tv: NSTextView) {
        let found = tv.photos(in: tv.selectedRange())
        let next = found.count == 1 ? found[0].photo : nil
        if next != photo { photo = next }
    }
}

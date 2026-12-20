import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
import MailStore
@testable import FarnsworthUI

/// GRE-546: photos inside the message text.
enum TestImages {
    /// An opaque image of `w` x `h` pixels, encoded as `type`, with an EXIF `orientation`.
    static func data(_ w: Int, _ h: Int, type: UTType = .png, orientation: Int = 1) -> Data {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        CGImageDestinationFinalize(dest)
        return out as Data
    }
}

final class InlinePhotoTests: XCTestCase {
    func testAPhotoIsShrunkToTheChosenSizeOnItsLongestSide() throws {
        let p = try XCTUnwrap(InlinePhoto(data: TestImages.data(4000, 3000), filename: "big.png", size: .large))
        XCTAssertEqual([p.pixelWidth, p.pixelHeight], [1280, 960])
        XCTAssertEqual(p.mimeType, "image/jpeg", "an opaque photo is sent as JPEG")
        XCTAssertEqual(p.filename, "big.jpg")
        let small = try XCTUnwrap(p.resized(to: .small))
        XCTAssertEqual([small.pixelWidth, small.pixelHeight], [320, 240])
        XCTAssertEqual(small.contentID, p.contentID, "a resize keeps the photo's place")
        let back = try XCTUnwrap(small.resized(to: .actual))
        XCTAssertEqual([back.pixelWidth, back.pixelHeight], [4000, 3000], "sizes start from the original")
    }

    /// Actual Size of a format every client shows sends the very bytes inserted.
    func testActualSizeOfAJPEGSendsItsOwnBytes() throws {
        let jpeg = TestImages.data(300, 200, type: .jpeg)
        let p = try XCTUnwrap(InlinePhoto(data: jpeg, filename: "a.jpg", size: .actual))
        XCTAssertEqual(p.data, jpeg)
        XCTAssertEqual(p.mimeType, "image/jpeg")
    }

    /// GRE-594: a photo's location never reaches the recipients, even at Actual Size; the rest of
    /// its metadata (the camera, the time) goes as Apple Mail sends it.
    func testAPhotosLocationIsNotSent() throws {
        let ctx = CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        let meta: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 37.76, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 122.46, kCGImagePropertyGPSLongitudeRef: "W"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifLensModel: "Test Lens"],
        ]
        CGImageDestinationAddImage(dest, ctx.makeImage()!, meta as CFDictionary)
        CGImageDestinationFinalize(dest)
        let tagged = out as Data
        func props(_ d: Data) -> [CFString: Any] {
            CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(d as CFData, nil)!, 0, nil) as! [CFString: Any]
        }
        XCTAssertNotNil(props(tagged)[kCGImagePropertyGPSDictionary], "the fixture must carry a location")
        for size in [PhotoSize.actual, .large, .small] {
            let p = try XCTUnwrap(InlinePhoto(data: tagged, filename: "a.jpg", size: size))
            XCTAssertNil(props(p.data)[kCGImagePropertyGPSDictionary], "\(size): the location was sent")
        }
        let actual = try XCTUnwrap(InlinePhoto(data: tagged, filename: "a.jpg", size: .actual))
        XCTAssertEqual([actual.pixelWidth, actual.pixelHeight], [300, 200])
        XCTAssertEqual(actual.mimeType, "image/jpeg")
    }

    /// A photo a phone took sideways (EXIF orientation 6) is sent upright.
    func testASidewaysPhotoIsSentUpright() throws {
        let p = try XCTUnwrap(InlinePhoto(data: TestImages.data(400, 200, type: .jpeg, orientation: 6),
                                          filename: "phone.jpg", size: .actual))
        XCTAssertEqual([p.pixelWidth, p.pixelHeight], [200, 400])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(p.data as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertEqual(props?[kCGImagePropertyPixelWidth] as? Int, 200, "the bytes themselves are upright")
        XCTAssertNotEqual(props?[kCGImagePropertyOrientation] as? Int, 6)
    }

    func testDataThatIsNotAnImageIsRefused() {
        XCTAssertNil(InlinePhoto(data: Data("not an image".utf8), filename: "x.png"))
    }

    // MARK: the text

    private func body(_ before: String, _ photo: InlinePhoto, _ after: String) -> NSAttributedString {
        let s = NSMutableAttributedString(string: before)
        s.append(InlinePhotoAttachment.string(for: photo))
        s.append(NSAttributedString(string: after))
        return s
    }

    func testThePhotoIsSentWhereItSitsInTheText() throws {
        let p = try XCTUnwrap(InlinePhoto(data: TestImages.data(100, 50), filename: "a.png", size: .actual))
        let html = RichTextHTML.html(from: body("Test test\n", p, "\nTest test"))
        XCTAssertEqual(html, "<div>Test test</div><div>\(RichTextHTML.imageTag(p))</div><div>Test test</div>")
        XCTAssertTrue(RichTextHTML.imageTag(p).contains("src=\"cid:\(p.contentID)\""))
        XCTAssertTrue(RichTextHTML.imageTag(p).contains("width=\"100\""))
        XCTAssertEqual(RichTextHTML.plainText(from: body("Test test\n", p, "\nTest test")),
                       "Test test\n[image: a.png]\nTest test")
        XCTAssertEqual(RichTextHTML.inlineImages(in: body("a", p, "b")).map(\.contentID), [p.contentID])
    }

    /// The name goes into an attribute, so it is escaped like any text.
    func testAPhotosNameIsEscapedInTheTag() throws {
        let p = try XCTUnwrap(InlinePhoto(data: TestImages.data(10, 10), filename: "a\"><script>.png", size: .actual))
        XCTAssertFalse(RichTextHTML.imageTag(p).contains("<script>"))
    }

    /// Any other attachment character (a pasted file icon) is dropped, never sent as U+FFFC.
    func testAForeignAttachmentCharacterIsDropped() {
        let s = NSMutableAttributedString(string: "a")
        s.append(NSAttributedString(attachment: NSTextAttachment()))
        s.append(NSAttributedString(string: "b"))
        XCTAssertEqual(RichTextHTML.html(from: s), "<div>ab</div>")
        XCTAssertEqual(RichTextHTML.plainText(from: s), "ab")
    }

    // MARK: compose

    typealias FakeComposing = ComposeModelTests.FakeComposing

    @MainActor
    func testADraftWithAPhotoSavesItInlineBesideTheFiles() async throws {
        let composing = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(), composing: composing)
        let p = try XCTUnwrap(InlinePhoto(data: TestImages.data(100, 50), filename: "a.png", size: .actual))
        m.body = body("Hi\n", p, "")
        m.addAttachments([ComposeAttachment(filename: "plan.pdf", mimeType: "application/pdf", data: Data([1]))])
        XCTAssertTrue(m.isDirty)
        XCTAssertEqual(m.attachments.map(\.filename), ["plan.pdf"], "the chips are files only")
        _ = await m.saveDraftNow()
        let sent = try XCTUnwrap(composing.lastSavedAttachments)
        XCTAssertEqual(sent.map(\.filename), ["plan.pdf", "a.png"])
        XCTAssertEqual(sent.map(\.contentID), [nil, p.contentID])
        m.autosaveTask?.cancel()
    }

    /// A resize changes no character, and is still an edit: the next save writes the smaller photo.
    @MainActor
    func testResizingAPhotoIsAnEdit() async throws {
        let composing = FakeComposing()
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(), composing: composing)
        let p = try XCTUnwrap(InlinePhoto(data: TestImages.data(4000, 3000), filename: "a.png", size: .large))
        m.body = body("Hi\n", p, "")
        _ = await m.saveDraftNow()
        XCTAssertEqual(composing.saveDraftCallCount, 1)
        _ = await m.saveDraftNow()
        XCTAssertEqual(composing.updateDraftCallCount, 0, "nothing changed, nothing written")
        m.body = body("Hi\n", try XCTUnwrap(p.resized(to: .small)), "")
        _ = await m.saveDraftNow()
        XCTAssertEqual(composing.updateDraftCallCount, 1, "the resize was written")
        XCTAssertLessThan(composing.lastUpdatedAttachments?.first?.data.count ?? .max, p.data.count)
        m.autosaveTask?.cancel()
    }

    /// A photo is re-sent with each write, so it autosaves at the attachments' pace (GRE-535).
    @MainActor
    func testAPhotoAutosavesAtTheAttachmentDelay() async throws {
        let m = await ComposeModel(intent: .new(to: "a@b.com"), store: try MailStore(), composing: FakeComposing())
        let p = try XCTUnwrap(InlinePhoto(data: TestImages.data(10, 10), filename: "a.png"))
        m.body = body("", p, "")
        m.scheduleAutosave()
        XCTAssertEqual(m.scheduledAutosaveDelay, m.attachmentAutosaveDelay)
        m.autosaveTask?.cancel()
    }
}

/// The editor's side: inserting, resizing and pasting photos, on a real text view.
@MainActor
final class InlinePhotoEditingTests: XCTestCase {
    override func setUp() { PhotoOriginals.directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    private func textView(_ text: String) -> QuoteTextView {
        let tv = QuoteTextView(usingTextLayoutManager: false)
        tv.isRichText = true
        tv.isEditable = true
        tv.allowsUndo = true
        tv.textStorage?.setAttributedString(NSAttributedString(string: text))
        return tv
    }
    private func photo(_ w: Int = 4000, _ h: Int = 3000) throws -> InlinePhoto {
        try XCTUnwrap(InlinePhoto(data: TestImages.data(w, h), filename: "a.png"))
    }

    func testAPhotoGoesInWhereTheCaretIs() throws {
        let tv = textView("Test test\nTest test")
        tv.setSelectedRange(NSRange(location: 10, length: 0))
        let p = try photo()
        XCTAssertTrue(tv.insertPhotos([p], replacing: tv.selectedRange()))
        XCTAssertEqual(tv.string, "Test test\n\u{FFFC}Test test")
        XCTAssertEqual(tv.photos(in: NSRange(location: 0, length: tv.string.utf16.count)).map(\.photo.contentID), [p.contentID])
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 11, length: 0), "the caret after the photo")
        XCTAssertEqual(p.size, .large, "inserted at Large")
    }

    func testNothingGoesIntoATextThatCannotBeEdited() throws {
        let tv = textView("x")
        tv.isEditable = false
        XCTAssertFalse(tv.insertPhotos([try photo()], replacing: NSRange(location: 0, length: 0)))
        XCTAssertEqual(tv.string, "x")
    }

    /// The selected photo alone, never the others (founder, 2026-11-03: a whole-message size was
    /// unintuitive); with no photo selected, nothing changes.
    func testResizeAppliesToTheSelectedPhotoOnly() throws {
        let tv = textView("")
        tv.insertPhotos([try photo(), try photo()], replacing: NSRange(location: 0, length: 0))
        let all = NSRange(location: 0, length: tv.string.utf16.count)
        tv.setSelectedRange(NSRange(location: 0, length: 1))
        tv.resizePhotos(to: .small)
        XCTAssertEqual(tv.photos(in: all).map(\.photo.size), [.small, .large])
        tv.setSelectedRange(NSRange(location: all.length, length: 0))
        tv.resizePhotos(to: .medium)
        XCTAssertEqual(tv.photos(in: all).map(\.photo.size), [.small, .large], "no photo selected: nothing")
    }

    /// The formatting bar's Image Size shows only while the selection is on exactly one photo.
    func testThePhotoSelectionFollowsTheSelection() throws {
        let tv = textView("ab")
        let p = try photo()
        tv.insertPhotos([p], replacing: NSRange(location: 1, length: 0))   // a, photo, b
        let selection = PhotoSelection()
        tv.setSelectedRange(NSRange(location: 1, length: 1)); selection.update(from: tv)
        XCTAssertEqual(selection.photo?.contentID, p.contentID)
        tv.setSelectedRange(NSRange(location: 0, length: 0)); selection.update(from: tv)
        XCTAssertNil(selection.photo, "the caret beside text: no Image Size")
    }

    func testAResizeCanBeUndone() throws {
        let tv = textView("")
        let undo = UndoManager()
        let host = UndoHost(undo)
        tv.delegate = host
        undo.groupsByEvent = false
        let p = try photo()
        undo.beginUndoGrouping(); tv.insertPhotos([p], replacing: NSRange(location: 0, length: 0)); undo.endUndoGrouping()
        tv.setSelectedRange(NSRange(location: 0, length: 1))   // the photo, as a click selects it
        undo.beginUndoGrouping(); tv.resizePhotos(to: .small); undo.endUndoGrouping()
        XCTAssertEqual(tv.photos(in: NSRange(location: 0, length: 1)).first?.photo.size, .small)
        undo.undo()
        XCTAssertEqual(tv.photos(in: NSRange(location: 0, length: 1)).first?.photo.size, .large)
        withExtendedLifetime(host) {}
    }

    // MARK: paste

    private func pasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: NSPasteboard.Name("fw-test-\(UUID().uuidString)"))
        pb.clearContents()
        return pb
    }

    func testCopiedImageDataPastesAsAPhoto() {
        let pb = pasteboard()
        pb.setData(TestImages.data(50, 40), forType: .png)
        XCTAssertEqual(PhotoSource.photos(from: pb)?.map(\.pixelWidth), [50])
    }

    /// A copied web page carries an image AND its text: the text is what was meant.
    func testImageDataBesideTextIsATextPaste() {
        let pb = pasteboard()
        pb.declareTypes([.string, .png], owner: nil)
        pb.setString("words", forType: .string)
        pb.setData(TestImages.data(50, 40), forType: .png)
        XCTAssertNil(PhotoSource.photos(from: pb))
    }

    func testImageFilesPasteAsPhotosButAMixOfFilesDoesNot() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let image = dir.appendingPathComponent("p.png"), doc = dir.appendingPathComponent("d.pdf")
        try TestImages.data(20, 10).write(to: image)
        try Data([1]).write(to: doc)
        let pb = pasteboard()
        pb.writeObjects([image as NSURL])
        XCTAssertEqual(PhotoSource.photos(from: pb)?.map(\.filename), ["p.png"])
        pb.clearContents()
        pb.writeObjects([image as NSURL, doc as NSURL])
        XCTAssertNil(PhotoSource.photos(from: pb), "files that are not all photos paste as before")
    }
}

/// A text view delegate that supplies an undo manager, as the window does in the app.
private final class UndoHost: NSObject, NSTextViewDelegate {
    let undo: UndoManager
    init(_ undo: UndoManager) { self.undo = undo }
    func undoManager(for view: NSTextView) -> UndoManager? { undo }
}

/// Founder, 2026-11-03: resizing a reopened draft's photo did nothing, because the draft holds only
/// the shrunk copy. Originals of photos inserted here are kept on this Mac; others say why.
final class PhotoOriginalsTests: XCTestCase {
    override func setUp() { PhotoOriginals.directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    func testAShrunkInsertKeepsItsOriginal() throws {
        let big = TestImages.data(4000, 3000)
        let p = try XCTUnwrap(InlinePhoto.inserted(data: big, filename: "a.png"))
        XCTAssertEqual(PhotoOriginals.load(p.contentID, matching: p.data), big)
    }

    func testAnInsertSentAsItIsKeepsNothing() throws {
        let small = TestImages.data(100, 80, type: .jpeg)
        let p = try XCTUnwrap(InlinePhoto.inserted(data: small, filename: "a.jpg"))
        XCTAssertNil(PhotoOriginals.stored(p.contentID), "the draft already holds the original")
    }

    /// The original goes only to a draft whose photo this app made from it (security review): a
    /// draft from elsewhere reusing the Content-ID gets its own bytes.
    func testTheOriginalGoesOnlyToACopyMadeFromIt() throws {
        let big = TestImages.data(4000, 3000)
        let p = try XCTUnwrap(InlinePhoto.inserted(data: big, filename: "a.png"))
        XCTAssertNil(PhotoOriginals.load(p.contentID, matching: TestImages.data(320, 240)), "a stranger's photo")
        let small = try XCTUnwrap(p.resizedNoting(to: .small))
        XCTAssertEqual(PhotoOriginals.load(p.contentID, matching: small.data), big, "a resize is recorded too")
    }

    /// A photo whose bytes are already small can be made no larger, and the menu says so.
    func testOnlyTheSizesAPhotoCanReachAreOffered() throws {
        let saved = try XCTUnwrap(InlinePhoto(data: TestImages.data(245, 320), filename: "a.png", size: .actual))
        XCTAssertFalse(saved.canResize(to: .small), "320 is its own size")
        XCTAssertFalse(saved.canResize(to: .large))
        XCTAssertEqual(InlinePhoto.size(fitting: 320), .small)
        XCTAssertEqual(InlinePhoto.size(fitting: 900), .large)
        XCTAssertEqual(InlinePhoto.size(fitting: 5000), .actual)
        let full = try XCTUnwrap(InlinePhoto(data: TestImages.data(4000, 3000), filename: "a.png", size: .small))
        XCTAssertTrue(full.canResize(to: .large))
        XCTAssertFalse(full.canResize(to: .small))
    }

    func testTheSweepRemovesOnlyOldOriginals() throws {
        PhotoOriginals.save(Data([1]), for: "old")
        PhotoOriginals.save(Data([2]), for: "new")
        let old = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: PhotoOriginals.directory, includingPropertiesForKeys: nil)
            .first { $0.pathExtension.isEmpty && (try? Data(contentsOf: $0)) == Data([1]) })
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -PhotoOriginals.keep - 60)],
                                              ofItemAtPath: old.path)
        PhotoOriginals.sweep()
        XCTAssertNil(PhotoOriginals.stored("old"))
        XCTAssertEqual(PhotoOriginals.stored("new"), Data([2]))
    }
}

extension InlinePhotoEditingTests {
    /// Copying, cutting or dragging a photo inside the text kept nothing of it (review of the 2026-11-03
    /// merge): it can not travel in RTFD. A copy pasted back is a photo of its own.
    @MainActor
    func testACopiedPhotoPastesAsAPhotoOfItsOwn() throws {
        let photo = try XCTUnwrap(InlinePhoto(data: TestImages.data(64, 48, type: .jpeg), filename: "a.jpg"))
        let source = QuoteTextView(usingTextLayoutManager: false)
        source.isRichText = true; source.isEditable = true
        let text = NSMutableAttributedString(string: "hi ")
        text.append(InlinePhotoAttachment.string(for: photo))
        text.append(NSAttributedString(string: " there"))
        source.textStorage?.setAttributedString(text)
        source.setSelectedRange(NSRange(location: 0, length: text.length))
        let board = NSPasteboard(name: NSPasteboard.Name("fw-test-\(UUID().uuidString)"))
        board.clearContents()
        XCTAssertTrue(source.writeSelection(to: board, types: source.writablePasteboardTypes))

        let target = QuoteTextView(usingTextLayoutManager: false)
        target.isRichText = true; target.isEditable = true
        XCTAssertTrue(target.readSelection(from: board, type: .rtfd))
        let pasted = RichTextHTML.inlineImages(in: target.textStorage!)
        XCTAssertEqual(target.textStorage?.string, text.string)
        XCTAssertEqual(pasted.count, 1, "the photo came across")
        XCTAssertEqual(pasted.first?.data, photo.data)
        XCTAssertNotEqual(pasted.first?.contentID, photo.contentID, "its own Content-ID")
        board.releaseGlobally()
    }
}

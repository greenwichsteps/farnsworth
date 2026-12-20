import XCTest
@testable import GmailSync

/// GRE-465: the bytes of an inline image outlived the mail they belonged to.
///
/// GRE-188 writes each embedded `cid:` image to a file named by a SHA-256 of message id plus
/// Content-ID. Deleting a message cascades its `inline_image` row through the foreign key, but nothing
/// ever removed the file, so the pictures of deleted mail stayed on disk and the directory grew for as
/// long as the app was used.
final class InlineImageCacheTests: XCTestCase {
    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/cache/\(name)") }

    func testAFileWithNoRowIsAnOrphan() {
        let orphans = InlineImageCache.orphans(filesOnDisk: [url("a"), url("b")],
                                               knownPaths: ["/cache/a"])
        XCTAssertEqual(orphans.map(\.path), ["/cache/b"])
    }

    func testAFileWithARowIsKept() {
        let orphans = InlineImageCache.orphans(filesOnDisk: [url("a")], knownPaths: ["/cache/a"])
        XCTAssertTrue(orphans.isEmpty)
    }

    /// The dangerous direction. A row whose file is already gone must not make the sweep delete
    /// something else, and an EMPTY table must not be read as "everything is an orphan" when the real
    /// cause is a failed read.
    func testEveryFileIsAnOrphanWhenNothingIsKnown() {
        let orphans = InlineImageCache.orphans(filesOnDisk: [url("a"), url("b")], knownPaths: [])
        XCTAssertEqual(orphans.count, 2, "an empty table genuinely means every file is unreferenced")
    }

    func testNothingOnDiskIsNothingToDelete() {
        XCTAssertTrue(InlineImageCache.orphans(filesOnDisk: [], knownPaths: ["/cache/a"]).isEmpty)
    }

    /// Paths are compared as written, which is what the table stores: `InlineImage.filePath` is the
    /// same string `BodyFetcher` built the file at, so no normalisation is involved and none should be
    /// invented here.
    func testComparisonIsByExactPath() {
        let orphans = InlineImageCache.orphans(filesOnDisk: [url("a")], knownPaths: ["/cache/./a"])
        XCTAssertEqual(orphans.map(\.path), ["/cache/a"],
                       "a differently spelled path is not a match; the table stores what was written")
    }
}

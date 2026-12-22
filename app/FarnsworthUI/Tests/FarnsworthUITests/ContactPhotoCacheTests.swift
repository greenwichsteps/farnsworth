import XCTest
import os
@testable import FarnsworthUI

private final class FakeFetcher: PhotoFetching, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [URL]())
    var calls: [URL] { state.withLock { $0 } }
    var fail = false
    func data(for url: URL) async throws -> Data {
        state.withLock { $0.append(url) }
        if fail { throw URLError(.notConnectedToInternet) }
        return Data("img".utf8)
    }
}

private final class SlowFetcher: PhotoFetching, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (running: 0, peak: 0, total: 0))
    var peak: Int { state.withLock { $0.peak } }
    var total: Int { state.withLock { $0.total } }
    var size = 3
    func data(for url: URL) async throws -> Data {
        state.withLock { $0.running += 1; $0.total += 1; $0.peak = max($0.peak, $0.running) }
        try? await Task.sleep(nanoseconds: 50_000_000)
        state.withLock { $0.running -= 1 }
        return Data(repeating: 1, count: size)
    }
}

/// Waits inside the fetch until released, so a test can act while a key is in flight.
private final class HeldFetcher: PhotoFetching, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (started: false, released: false))
    var started: Bool { state.withLock { $0.started } }
    func release() { state.withLock { $0.released = true } }
    func data(for url: URL) async throws -> Data {
        state.withLock { $0.started = true }
        while !state.withLock({ $0.released }) { try? await Task.sleep(nanoseconds: 1_000_000) }
        return Data("img".utf8)
    }
}

final class ContactPhotoCacheTests: XCTestCase {
    private var dir: URL!
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("photo-cache-\(UUID().uuidString)")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }
    private func files() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] }

    func testSizedRewritesSizeSuffixes() {
        XCTAssertEqual(ContactPhotoCache.sized("https://lh3.googleusercontent.com/a/abc=s100"), "https://lh3.googleusercontent.com/a/abc=s96-c")
        XCTAssertEqual(ContactPhotoCache.sized("https://lh3.googleusercontent.com/a/abc=s48-c"), "https://lh3.googleusercontent.com/a/abc=s96-c")
        XCTAssertEqual(ContactPhotoCache.sized("https://example.com/p.png"), "https://example.com/p.png")
        XCTAssertEqual(ContactPhotoCache.sized("https://lh3.googleusercontent.com/a/abc"), "https://lh3.googleusercontent.com/a/abc")
    }

    func testMissFetchesOnceThenDiskHit() async {
        let f = FakeFetcher()
        let cache = ContactPhotoCache(directory: dir, fetcher: f)
        let first = await cache.imageData(for: "https://lh3.googleusercontent.com/a/abc=s100")
        let second = await cache.imageData(for: "https://lh3.googleusercontent.com/a/abc=s100")
        XCTAssertEqual(first, Data("img".utf8))
        XCTAssertEqual(second, first)
        XCTAssertEqual(f.calls.map(\.absoluteString), ["https://lh3.googleusercontent.com/a/abc=s96-c"])
        XCTAssertEqual(files().count, 1)
    }

    func testFailingFetchReturnsNilAndWritesNothing() async {
        let f = FakeFetcher(); f.fail = true
        let cache = ContactPhotoCache(directory: dir, fetcher: f)
        let d = await cache.imageData(for: "https://lh3.googleusercontent.com/a.png")
        XCTAssertNil(d)
        XCTAssertTrue(files().isEmpty)
    }

    func testNonHTTPSchemesRefused() async {
        let f = FakeFetcher()
        let cache = ContactPhotoCache(directory: dir, fetcher: f)
        let a = await cache.imageData(for: "file:///etc/passwd")
        let b = await cache.imageData(for: "ftp://example.com/a.png")
        XCTAssertNil(a); XCTAssertNil(b)
        XCTAssertTrue(f.calls.isEmpty)
    }

    /// Final review item 1: everything not referenced goes, everything referenced stays, and the
    /// file name is the SHA of the SIZED url (so `=s100` and `=s96-c` name one file).
    func testPruneDeletesEveryFileNotReferenced() async {
        let cache = ContactPhotoCache(directory: dir, fetcher: FakeFetcher())
        _ = await cache.imageData(for: "https://lh3.googleusercontent.com/a.png")
        _ = await cache.imageData(for: "https://lh3.googleusercontent.com/b.png")
        _ = await cache.imageData(for: "https://lh3.googleusercontent.com/c=s100")
        XCTAssertEqual(files().count, 3)
        await cache.prune(keeping: ["https://lh3.googleusercontent.com/b.png", "https://lh3.googleusercontent.com/c=s48"],
                          writtenBefore: Date().addingTimeInterval(1))
        XCTAssertEqual(Set(files()), [ContactPhotoCache.fileName(for: "https://lh3.googleusercontent.com/b.png"),
                                      ContactPhotoCache.fileName(for: "https://lh3.googleusercontent.com/c=s96-c")])
        let f = FakeFetcher()
        let again = ContactPhotoCache(directory: dir, fetcher: f)
        _ = await again.imageData(for: "https://lh3.googleusercontent.com/b.png")
        XCTAssertTrue(f.calls.isEmpty, "a kept file is still a disk hit")
    }

    /// A file written after the referenced set was read may belong to a newer book: kept.
    func testPruneKeepsAFileWrittenAfterTheCutoff() async {
        let cache = ContactPhotoCache(directory: dir, fetcher: FakeFetcher())
        let cutoff = Date().addingTimeInterval(-60)
        _ = await cache.imageData(for: "https://lh3.googleusercontent.com/a.png")
        await cache.prune(keeping: [], writtenBefore: cutoff)
        XCTAssertEqual(files().count, 1)
    }

    /// A key being fetched is never deleted, even when its file has already landed.
    func testPruneSkipsAKeyInFlight() async throws {
        let f = HeldFetcher()
        let cache = ContactPhotoCache(directory: dir, fetcher: f)
        let url = "https://lh3.googleusercontent.com/held.png"
        let fetch = Task { await cache.imageData(for: url) }
        let deadline = Date().addingTimeInterval(10)
        while !f.started && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(f.started)
        // The file lands while the key is still in flight (as between the write and the bookkeeping).
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("img".utf8).write(to: dir.appendingPathComponent(ContactPhotoCache.fileName(for: url)))
        await cache.prune(keeping: [], writtenBefore: Date().addingTimeInterval(60))
        XCTAssertEqual(files(), [ContactPhotoCache.fileName(for: url)], "an in-flight key must not be deleted")
        f.release()
        _ = await fetch.value
    }

    func testOversizedBodyIsNilAndNotWritten() async {
        let f = SlowFetcher(); f.size = ContactPhotoCache.maxBytes + 1
        let cache = ContactPhotoCache(directory: dir, fetcher: f)
        let d = await cache.imageData(for: "https://lh3.googleusercontent.com/big.png")
        XCTAssertNil(d)
        XCTAssertTrue(files().isEmpty)
    }

    func testConcurrentCallsForOneURLFetchOnce() async {
        let f = SlowFetcher()
        let cache = ContactPhotoCache(directory: dir, fetcher: f)
        async let a = cache.imageData(for: "https://lh3.googleusercontent.com/a.png")
        async let b = cache.imageData(for: "https://lh3.googleusercontent.com/a.png")
        let (x, y) = await (a, b)
        XCTAssertNotNil(x); XCTAssertEqual(x, y)
        XCTAssertEqual(f.total, 1)
    }

    func testAtMostFourFetchesRunAtOnce() async {
        let f = SlowFetcher()
        let cache = ContactPhotoCache(directory: dir, fetcher: f)
        await withTaskGroup(of: Void.self) { g in
            for i in 0..<12 { g.addTask { _ = await cache.imageData(for: "https://lh3.googleusercontent.com/\(i).png") } }
        }
        XCTAssertEqual(f.total, 12)
        XCTAssertLessThanOrEqual(f.peak, 4)
        XCTAssertGreaterThan(f.peak, 1)
    }
}

/// GRE-594: a contact photo is fetched only from Google's https photo host.
final class ContactPhotoHostTests: XCTestCase {
    func testOnlyGooglesHttpsPhotoHost() {
        XCTAssertTrue(ContactPhotoCache.isGooglePhoto(URL(string: "https://lh3.googleusercontent.com/a/x=s100")!))
        XCTAssertFalse(ContactPhotoCache.isGooglePhoto(URL(string: "http://lh3.googleusercontent.com/a/x")!), "plain http")
        XCTAssertFalse(ContactPhotoCache.isGooglePhoto(URL(string: "https://tracker.example/p.png")!), "another host")
        XCTAssertFalse(ContactPhotoCache.isGooglePhoto(URL(string: "https://googleusercontent.com.evil.example/p")!), "a lookalike")
        XCTAssertFalse(ContactPhotoCache.isGooglePhoto(URL(string: "https://lh3.googleusercontent.com:8443/p")!), "a port")
    }
}

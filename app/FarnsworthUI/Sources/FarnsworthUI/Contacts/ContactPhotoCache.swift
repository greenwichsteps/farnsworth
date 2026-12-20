import Foundation
import CryptoKit

public protocol PhotoFetching: Sendable { func data(for url: URL) async throws -> Data }

/// No Authorization header, no URLCache (the disk cache below is ours), no cookies. One session for
/// the app's life; a body over `ContactPhotoCache.maxBytes` is refused while it streams in.
public struct LivePhotoFetcher: PhotoFetching {
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config)
    }

    public func data(for url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        let (bytes, response) = try await session.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        if response.expectedContentLength > Int64(ContactPhotoCache.maxBytes) { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > ContactPhotoCache.maxBytes { throw URLError(.dataLengthExceedsMaximum) }
        }
        return data
    }
}

/// Disk cache of Google photos, keyed by SHA-256 of the sized URL, under the given directory.
public actor ContactPhotoCache {
    /// No photo is larger than this: a bigger body is refused, never written.
    public static let maxBytes = 2_000_000
    static let maxConcurrentFetches = 4

    private let directory: URL
    private let fetcher: any PhotoFetching
    private var inFlight: [String: Task<Data?, Never>] = [:]
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(directory: URL, fetcher: any PhotoFetching) {
        self.directory = directory; self.fetcher = fetcher
    }

    /// Requests the image at 96 px: a googleusercontent URL with a size suffix (`=s100`, `=s96-c`)
    /// has it replaced by `=s96-c`; others unchanged.
    public static func sized(_ url: String) -> String {
        guard url.contains("googleusercontent.com"),
              let range = url.range(of: "=s[0-9]+(-c)?$", options: .regularExpression) else { return url }
        return url.replacingCharacters(in: range, with: "=s96-c")
    }

    private static func hex(_ sized: String) -> String {
        SHA256.hash(data: Data(sized.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(forSized sized: String) -> URL { directory.appendingPathComponent(Self.hex(sized)) }

    private func acquire() async {
        if running < Self.maxConcurrentFetches { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }

    private func fetchAndStore(_ remote: URL, file: URL) async -> Data? {
        await acquire()
        defer { release() }
        guard let data = try? await fetcher.data(for: remote), !data.isEmpty, data.count <= Self.maxBytes else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
        return data
    }

    /// Disk hit, else fetch (at most 4 at once, one per URL), write, return; nil on failure, an
    /// oversized body, or a non-http(s) URL.
    public func imageData(for url: String) async -> Data? {
        let sized = Self.sized(url)
        guard let remote = URL(string: sized), Self.isGooglePhoto(remote) else { return nil }
        let file = fileURL(forSized: sized)
        if let cached = try? Data(contentsOf: file) { return cached }
        if let existing = inFlight[sized] { return await existing.value }
        let task = Task { await fetchAndStore(remote, file: file) }
        inFlight[sized] = task
        let result = await task.value
        inFlight[sized] = nil
        return result
    }

    /// A photo URL the People API gives: https on Google's photo host, nothing else (GRE-594). A URL
    /// from anywhere else would be a fetch Farnsworth makes on a stranger's say-so.
    static func isGooglePhoto(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.port == nil,
              let host = url.host?.lowercased() else { return false }
        return host == "googleusercontent.com" || host.hasSuffix(".googleusercontent.com")
    }

    /// The file a photo URL is cached under: SHA-256 of the sized URL, in hex.
    static func fileName(for url: String) -> String { hex(sized(url)) }

    /// Deletes every file in the directory that is not the photo of a URL in `urls` (final review:
    /// photos of contacts that are gone were kept forever). Two kinds are spared even when not in
    /// `urls`: a key being fetched now, and a file written at or after `cutoff`, the moment the
    /// caller read `urls`, since a newer book may already reference it. Synchronous on the actor, so
    /// no fetch can start or finish while it runs.
    public func prune(keeping urls: Set<String>, writtenBefore cutoff: Date) {
        let keep = Set(urls.map(Self.fileName(for:))).union(inFlight.keys.map(Self.hex))
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files where !keep.contains(file.lastPathComponent) {
            let written = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let written, written >= cutoff { continue }
            try? fm.removeItem(at: file)
        }
    }
}

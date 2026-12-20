import Foundation
import CryptoKit
import os
import GmailAPI
import MailStore

public struct BodyFetcher: Sendable {
    /// GRE-188 §5.2: an inline image over this size is skipped, so a hostile message cannot fill the disk.
    public static let maxInlineImageBytes = 10 * 1024 * 1024

    private static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "BodyFetcher")

    private let api: any GmailAPIClient
    private let accountId: String
    private let store: MailStore
    private let inlineImageDirectory: URL
    private let maxInlineImageBytes: Int

    /// `inlineImageDirectory` receives the bytes of embedded `cid:` images (GRE-188): the app passes its
    /// cache directory, tests a temporary one. It is created on the first write.
    /// Which account's mail this fetches and caches (GRE-205). Every row it writes — the body, the
    /// attachments, the inline images, and the message's own `hasAttachments` — is keyed by
    /// (account, id) now, so without this they would all be filed under the migrated account: a
    /// foreign-key violation for a second account's mail, swallowed into a permanently blank
    /// reading pane, or a silent overwrite of the first account's body on a colliding id.
    public init(api: any GmailAPIClient, store: MailStore, inlineImageDirectory: URL,
                maxInlineImageBytes: Int = BodyFetcher.maxInlineImageBytes,
                accountId: String = Account.migratedID) {
        self.accountId = accountId
        self.api = api; self.store = store
        self.inlineImageDirectory = inlineImageDirectory; self.maxInlineImageBytes = maxInlineImageBytes
    }

    /// At most this many `.attachment` inline images are fetched concurrently (controller ruling T3-1):
    /// a message with several large inline photos must not serialize one `attachments.get` after
    /// another before the reading pane can open.
    private static let maxConcurrentImageFetches = 4

    /// Fetch one message's full body, parse it, and cache body + attachment refs + inline images in the
    /// store. Requires the message row to already exist (synced by B); FKs depend on it.
    @discardableResult
    public func fetchBody(messageID: String) async throws -> ParsedBody {
        // One timing line per download, success or failure (founder, 2026-09-29: one open waited 9 s on
        // Gmail and nothing could say why). `stage` names where a failure happened.
        let start = ContinuousClock.now
        var stage = "messages.get"
        do {
        let full = try await api.messageFull(id: messageID)
        let parsed = ReceivedMIME.parse(full)
        let gotMessage = ContinuousClock.now
        // Only images the HTML actually embeds are worth a fetch and a file (controller ruling T3-1): the
        // parser can report an inline part nothing in the body points to, which would otherwise cost a
        // call and disk space for nothing anyone will ever see.
        let referenced = parsed.html.map(Self.referencedContentIDs(inHTML:)) ?? []
        let toSave = parsed.inlineImages.filter { referenced.contains($0.contentId.lowercased()) }
        // Images before the body row, so a body marked checked already has every image it could get.
        stage = "inline images"
        let images = await saveInlineImages(toSave, messageID: messageID)
        let retryableFailure = images.retryable
        let imagesDone = ContinuousClock.now
        stage = "store"
        // GRE-466: a RETRYABLE failure leaves the body unstamped, so the next open tries again.
        //
        // Stamping unconditionally meant one transient 500 on `attachments.get` blanked that image for
        // good: the file was never written, the body was marked checked, and nothing ever re-examined it.
        //
        // Only retryable failures defer the stamp. A permanent one (a 404 on an attachment Gmail no
        // longer has, a malformed part) still stamps, deliberately: leaving it unstamped would re-fetch
        // the whole body on EVERY open of that message, forever, to fail the same way. This is the
        // distinction GRE-415 wants a full taxonomy for; `GmailError.isRetryable` already carries enough
        // of it for this decision.
        // GRE-382: the invitation, resolved. Text over the parser's cap is dropped, never stored. A FAILED
        // .ics fetch (GRE-466 shape) keeps whatever was stored before, stamp included, so the catch-up
        // retries and a transient error never erases an invite; only cancellation is rethrown.
        var calendarText: String?
        var keepStored = false
        switch parsed.calendar {
        case .text(let s): calendarText = s
        case .attachment(let id):
            do {
                let part = try await api.getAttachment(messageId: messageID, attachmentId: id)
                if let raw = part.data, let bytes = Data(base64URLEncoded: raw) {
                    calendarText = String(data: bytes, encoding: .utf8)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                keepStored = true
            }
        case nil: break
        }
        if let t = calendarText, t.utf8.count > ICSParser.maxInput { calendarText = nil }
        let invite = calendarText.flatMap(ICSParser.parse)
        let previous = keepStored ? try await store.body(messageID: messageID, accountId: accountId) : nil
        try await store.setBody(MessageBody(messageId: messageID, html: parsed.html, plain: parsed.plain,
                                            inlineImagesCheckedAt: retryableFailure ? nil : Date(),
                                            accountId: accountId,
                                            calendar: keepStored ? previous?.calendar : calendarText,
                                            calendarUID: keepStored ? previous?.calendarUID : invite?.uid,
                                            calendarSequence: keepStored ? previous?.calendarSequence : invite?.sequence,
                                            calendarCheckedAt: keepStored ? previous?.calendarCheckedAt : Date()),
                                messageID: messageID)
        // Headers sync never captured (mail synced before reply headers were kept) are in this download.
        if let reply = ReplyHeaders(headers: full.headers ?? []) {
            try await store.captureReplyHeaders(messageID: messageID, accountId: accountId,
                                                messageId: reply.messageId, references: reply.references,
                                                replyTo: reply.replyTo)
        }
        // GRE-574: likewise the List-Unsubscribe pair, so an older newsletter offers Unsubscribe once opened.
        if let unsubscribe = UnsubscribeHeaders(headers: full.headers ?? []) {
            try await store.captureListUnsubscribe(messageID: messageID, accountId: accountId,
                                                   listUnsubscribe: unsubscribe.listUnsubscribe,
                                                   post: unsubscribe.post)
        }
        // Security review L2: likewise whether Gmail confirmed the sender, for "Always load images".
        if let confirmed = SenderAuthentication.confirmed(headers: full.headers ?? []) {
            try await store.captureSenderAuthenticated(messageID: messageID, accountId: accountId, confirmed: confirmed)
        }
        // Replaced whole, in one write: never half a set, never an earlier download's rows beside these.
        try await store.replaceAttachments(forMessage: messageID, accountId: accountId, with: parsed.attachments.map {
            Attachment(id: $0.attachmentId, messageId: messageID, filename: $0.filename, mimeType: $0.mimeType,
                       size: $0.size, accountId: accountId)
        })
        if !parsed.attachments.isEmpty, var m = try await store.message(id: messageID, accountId: accountId) {
            m.hasAttachments = true
            try await store.upsertMessages([m])
        }
        Self.perf.notice("""
            body fetch: messages.get \(Self.ms(start, gotMessage)) ms, html \(parsed.html?.utf8.count ?? 0) B, \
            plain \(parsed.plain?.utf8.count ?? 0) B, inline images \(toSave.count) (\(images.fetched) downloaded, \
            \(images.bytes) B, slowest \(images.slowestMs) ms, \(images.failed) failed) in \
            \(Self.ms(gotMessage, imagesDone)) ms, attachments \(parsed.attachments.count), \
            store \(Self.ms(imagesDone)) ms, total \(Self.ms(start)) ms
            """)
        return parsed
        } catch {
            Self.perf.notice("""
                body fetch FAILED at \(stage, privacy: .public) after \(Self.ms(start)) ms: \
                \(Self.errorKind(error), privacy: .public)
                """)
            throw error
        }
    }

    /// The timing lines' log: the app's `perf` category, read with `/usr/bin/log show ... category ==
    /// "perf"` beside `PerfTrace`'s. Counts, bytes and milliseconds only, never an id, subject or address.
    private static let perf = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "perf")

    static func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant = .now) -> Int {
        let d = to - from
        return Int(d.components.seconds) * 1000 + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// What kind of failure, and nothing else: an HTTP error's body is Gmail's text and can name the
    /// message, so only its status is kept.
    static func errorKind(_ error: Error) -> String {
        if let gmail = error as? GmailError {
            switch gmail {
            case .http(let status, _): return "HTTP \(status)"
            case .historyTooOld: return "historyTooOld"
            case .pagingStalled: return "pagingStalled"
            }
        }
        if let url = error as? URLError { return "URLError \(url.code.rawValue)" }
        return String(describing: type(of: error))
    }

    /// Which Content-IDs the HTML body embeds by `cid:` (controller ruling T3-1). Matched
    /// case-insensitively and percent-decoded, because the Task 5 `data:` rewrite percent-decodes a
    /// `cid:` target before its own lookup, and the two must agree on what "referenced" means.
    private static func referencedContentIDs(inHTML html: String) -> Set<String> {
        guard let regex = try? NSRegularExpression(pattern: #"cid:([^"'\s>)]+)"#, options: .caseInsensitive)
        else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        var ids = Set<String>()
        regex.enumerateMatches(in: html, range: range) { match, _, _ in
            guard let match, let captured = Range(match.range(at: 1), in: html) else { return }
            let raw = String(html[captured])
            ids.insert((raw.removingPercentEncoding ?? raw).lowercased())
        }
        return ids
    }

    /// Best-effort (§5.2): an image that is over the cap, or fails to fetch or save, is logged and
    /// skipped, and renders blank. It never fails the body fetch. `.attachment` images are fetched with
    /// bounded concurrency (controller ruling T3-1, at most `maxConcurrentImageFetches` at once) so
    /// several inline photos do not serialize one call after another; `.data` images need no fetch and
    /// share the same bound trivially.
    /// Returns true if any image failed in a way worth retrying (GRE-466).
    /// What one message's inline images cost, for the timing line, and whether any failure is worth a
    /// retry (GRE-466).
    struct ImageBatch { var retryable = false; var fetched = 0; var failed = 0; var bytes = 0; var slowestMs = 0 }

    private func saveInlineImages(_ images: [ParsedInlineImage], messageID: String) async -> ImageBatch {
        await withTaskGroup(of: ImageResult.self) { group in
            var next = 0
            func addNext() {
                guard next < images.count else { return }
                let image = images[next]
                next += 1
                group.addTask { await self.saveOneInlineImage(image, messageID: messageID) }
            }
            for _ in 0..<min(Self.maxConcurrentImageFetches, images.count) { addNext() }
            var batch = ImageBatch()
            while let one = await group.next() {
                batch.retryable = batch.retryable || one.retryable
                if one.downloaded { batch.fetched += 1 }
                if one.failed { batch.failed += 1 }
                batch.bytes += one.bytes
                batch.slowestMs = max(batch.slowestMs, one.ms)
                addNext()
            }
            return batch
        }
    }

    /// One image's outcome. `downloaded` is an `attachments.get` round trip, which `ms` times; an image
    /// carried in the body itself costs no request.
    struct ImageResult: Sendable {
        var retryable = false, failed = false, downloaded = false
        var bytes = 0, ms = 0
    }

    /// One image: fetch its bytes if it is behind `attachments.get`, enforce the cap on the decoded
    /// bytes, then write the file and the row. Errors are logged (privacy-redacted) and swallowed here,
    /// never propagated, which is what makes one bad image harmless to the rest of the batch.
    /// Returns true if this image failed in a way worth retrying (GRE-466). Over-cap is not a failure:
    /// the image is skipped on purpose and retrying would skip it again.
    private func saveOneInlineImage(_ image: ParsedInlineImage, messageID: String) async -> ImageResult {
        if let size = image.size, size > maxInlineImageBytes {
            Self.log.info("skipped an inline image declared over the size cap (\(size) bytes)")
            return ImageResult()
        }
        let start = ContinuousClock.now
        var result = ImageResult()
        do {
            let bytes: Data
            switch image.source {
            case .data(let data):
                bytes = data
            case .attachment(let id):
                result.downloaded = true
                bytes = try await AttachmentFetcher(api: api).fetch(Attachment(id: id, messageId: messageID))
                result.ms = Self.ms(start)
            }
            result.bytes = bytes.count
            guard bytes.count <= maxInlineImageBytes else {
                Self.log.info("skipped an inline image over the size cap (\(bytes.count) bytes)")
                return result
            }
            let file = Self.fileURL(in: inlineImageDirectory, messageID: messageID, contentID: image.contentId)
            try FileManager.default.createDirectory(at: inlineImageDirectory, withIntermediateDirectories: true)
            try bytes.write(to: file, options: .atomic)
            try await store.upsertInlineImage(InlineImage(messageId: messageID, contentId: image.contentId,
                                                          mimeType: image.mimeType, filePath: file.path, accountId: accountId))
            return result
        } catch {
            Self.log.error("skipped an inline image: \(String(describing: error), privacy: .private)")
            // Only a Gmail error can say whether retrying is worth it. Anything else (a disk write, a
            // parse) is treated as permanent: re-fetching the whole body on every open to fail the same
            // way costs more than one blank image.
            result.failed = true
            result.ms = Self.ms(start)
            result.retryable = (error as? GmailError)?.isRetryable ?? false
            return result
        }
    }

    /// Where one image's bytes go. Named by a SHA-256 of the message id and Content-ID, never by the
    /// Content-ID itself: that header is sender-controlled, and a `../` in it must not choose the path.
    static func fileURL(in directory: URL, messageID: String, contentID: String) -> URL {
        let digest = SHA256.hash(data: Data("\(messageID)\u{0}\(contentID)".utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name, isDirectory: false)
    }
}

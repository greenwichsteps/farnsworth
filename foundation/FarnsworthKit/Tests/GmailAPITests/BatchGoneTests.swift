import XCTest
@testable import GmailAPI

/// A message deleted between `history.list` and the metadata fetch comes back 404 inside the batch.
/// Before this, the parser discarded every error envelope, so a 404 looked exactly like a 429 and was
/// retried for ~79 s of backoff and then reported missing, which reopened the backfill.
final class BatchGoneTests: XCTestCase {
    /// Every sub-request carries a Content-ID derived from its message id, because Google echoes it on
    /// the response part as `response-<id>`, and a 404 body does not name the message.
    func testEachSubrequestCarriesAContentIDNamingItsMessage() throws {
        let body = String(data: GmailBatch.requestBody(messageIDs: ["M1", "M2"], boundary: "B"), encoding: .utf8)!
        XCTAssertTrue(body.contains("Content-ID: <msg-M1>\r\n"))
        XCTAssertTrue(body.contains("Content-ID: <msg-M2>\r\n"))
        // The Content-ID is a MIME part header, so it must precede the embedded request line.
        let cid = try XCTUnwrap(body.range(of: "Content-ID: <msg-M1>")).lowerBound
        let get = try XCTUnwrap(body.range(of: "GET /gmail/v1/users/me/messages/M1")).lowerBound
        XCTAssertLessThan(cid, get)
    }

    /// Shaped like Gmail's batch response: a response boundary of its own choosing, per-part
    /// `Content-Type: application/http` plus the echoed `Content-ID: <response-...>`, then the inner
    /// HTTP status line, inner headers, and a pretty-printed JSON body.
    private func part(_ id: String, status: String, body: String) -> String {
        """
        --batch_resp_Zx81\r
        Content-Type: application/http\r
        Content-ID: <response-msg-\(id)>\r
        \r
        HTTP/1.1 \(status)\r
        Content-Type: application/json; charset=UTF-8\r
        Vary: Origin\r
        Vary: X-Origin\r
        Vary: Referer\r
        \r
        \(body)\r

        """
    }

    private func message(_ id: String) -> String {
        """
        {
          "id": "\(id)",
          "threadId": "T\(id)",
          "labelIds": [
            "INBOX"
          ],
          "snippet": "HTTP/1.1 404 Not Found is in this snippet on purpose",
          "payload": {
            "headers": [
              { "name": "Subject", "value": "Content-ID: <response-msg-OK> \\"quoted\\"" }
            ]
          }
        }
        """
    }

    private func error(_ code: Int, _ status: String, _ message: String) -> String {
        """
        {
          "error": {
            "code": \(code),
            "message": "\(message)",
            "errors": [
              { "message": "\(message)", "domain": "global", "reason": "\(status)" }
            ],
            "status": "\(status)"
          }
        }
        """
    }

    private var mixed: Data {
        let s = part("OK", status: "200 OK", body: message("OK"))
            + part("GONE", status: "404 Not Found", body: error(404, "notFound", "Requested entity was not found."))
            + part("SLOW", status: "429 Too Many Requests",
                   body: error(429, "rateLimitExceeded", "Too many concurrent requests for user"))
            + "--batch_resp_Zx81--\r\n"
        return Data(s.utf8)
    }

    func testA200IsAMessageA404IsGoneAndA429IsNeither() {
        let parsed = GmailBatch.parseMetadataResponse(mixed)
        XCTAssertEqual(parsed.messages.map(\.id), ["OK"])
        XCTAssertEqual(parsed.goneIDs, ["GONE"])
    }

    /// A 5xx or a 403 rate limit is retryable, exactly as before: never gone.
    func testServerErrorsAndForbiddenAreNotGone() {
        let s = part("A", status: "500 Internal Server Error", body: error(500, "backendError", "Backend Error"))
            + part("B", status: "403 Forbidden", body: error(403, "rateLimitExceeded", "Rate Limit Exceeded"))
            + part("C", status: "503 Service Unavailable", body: error(503, "backendError", "Unavailable"))
            + "--batch_resp_Zx81--\r\n"
        let parsed = GmailBatch.parseMetadataResponse(Data(s.utf8))
        XCTAssertTrue(parsed.messages.isEmpty)
        XCTAssertTrue(parsed.goneIDs.isEmpty)
    }

    /// A 404 whose part cannot be attributed to a request we made is NOT gone: without the id there
    /// is nothing safe to delete, so it falls back to today's retry.
    func testA404WithoutARecognisableContentIDIsNotGone() {
        let noCID = """
            --b\r
            Content-Type: application/http\r
            \r
            HTTP/1.1 404 Not Found\r
            Content-Type: application/json\r
            \r
            \(error(404, "notFound", "Requested entity was not found."))\r
            --b\r
            Content-Type: application/http\r
            Content-ID: <response-somethingElse>\r
            \r
            HTTP/1.1 404 Not Found\r
            \r
            {}\r
            --b--\r

            """
        XCTAssertTrue(GmailBatch.parseMetadataResponse(Data(noCID.utf8)).goneIDs.isEmpty)
    }

    /// The Content-ID of one part must not leak onto a later part that has none.
    func testAContentIDDoesNotCarryOverToTheNextPart() {
        let s = part("OK", status: "200 OK", body: message("OK"))
            + """
            --batch_resp_Zx81\r
            Content-Type: application/http\r
            \r
            HTTP/1.1 404 Not Found\r
            \r
            {}\r

            """
            + "--batch_resp_Zx81--\r\n"
        XCTAssertTrue(GmailBatch.parseMetadataResponse(Data(s.utf8)).goneIDs.isEmpty)
    }

    /// The shape only the BOUNDARY reset guards (whole-branch review, Minor 2): a part that carries
    /// our Content-ID but no recognisable status line (truncated, or an odd status), then a part with
    /// no Content-ID and a 404. Without the boundary reset the first part's id survives to the second
    /// part's 404 and is marked gone, which deletes a message Gmail never said was deleted.
    func testAContentIDFromAPartWithNoStatusLineDoesNotReachTheNextPartsStatus() {
        let s = """
            --batch_resp_Zx81\r
            Content-Type: application/http\r
            Content-ID: <response-msg-KEEP>\r
            \r
            HTTP/1.1 OK-ish\r
            \r
            {}\r
            --batch_resp_Zx81\r
            Content-Type: application/http\r
            \r
            HTTP/1.1 404 Not Found\r
            \r
            {}\r
            --batch_resp_Zx81--\r

            """
        XCTAssertTrue(GmailBatch.parseMetadataResponse(Data(s.utf8)).goneIDs.isEmpty)
    }

    /// The old entry point still returns just the messages.
    func testParseMetadataStillReturnsOnlyMessages() {
        XCTAssertEqual(GmailBatch.parseMetadata(mixed).map(\.id), ["OK"])
    }
}

/// The round loop `LiveGmailAPI.messagesMetadata` runs, extracted so it can be tested without a
/// network: `LiveGmailAPI` goes straight to `URLSession.shared` and has no injectable transport.
final class MetadataRoundsTests: XCTestCase {
    private func meta(_ id: String) -> GmailMessageMeta {
        GmailMessageMeta(id: id, threadId: "t", labelIds: nil, snippet: nil, internalDate: nil,
                         sizeEstimate: nil, payload: nil)
    }

    private actor Log {
        var requests: [[String]] = []
        var sleeps: [Int] = []
        func asked(_ ids: [String]) { requests.append(ids) }
        func slept(_ n: Int) { sleeps.append(n) }
    }

    func testAGoneIDIsNeverReRequestedAndCostsNoBackoff() async throws {
        let log = Log()
        let batch = try await GmailBatch.collectMetadata(
            ids: ["a", "gone"],
            fetch: { ids in
                await log.asked(ids)
                return GmailBatch.MetadataParse(messages: ids.contains("a") ? [self.meta("a")] : [],
                                                goneIDs: ids.contains("gone") ? ["gone"] : [])
            },
            sleep: { await log.slept($0) })
        XCTAssertEqual(batch.messages.map(\.id), ["a"])
        XCTAssertEqual(batch.goneIDs, ["gone"])
        XCTAssertEqual(batch.missingIDs, [])
        let requests = await log.requests
        let sleeps = await log.sleeps
        XCTAssertEqual(requests, [["a", "gone"]])
        XCTAssertEqual(sleeps, [], "a round with nothing left to retry must not back off")
    }

    /// Unchanged behaviour for a rate limit: retried with backoff, then reported missing.
    func testARateLimitedIDIsRetriedEveryRoundAndThenReportedMissing() async throws {
        let log = Log()
        let batch = try await GmailBatch.collectMetadata(
            ids: ["a", "slow", "gone"], maxRounds: 3,
            fetch: { ids in
                await log.asked(ids)
                return GmailBatch.MetadataParse(messages: ids.contains("a") ? [self.meta("a")] : [],
                                                goneIDs: ids.contains("gone") ? ["gone"] : [])
            },
            sleep: { await log.slept($0) })
        XCTAssertEqual(batch.missingIDs, ["slow"])
        XCTAssertEqual(batch.goneIDs, ["gone"])
        let requests = await log.requests
        let sleeps = await log.sleeps
        XCTAssertEqual(requests, [["a", "slow", "gone"], ["slow"], ["slow"]])
        XCTAssertEqual(sleeps, [0, 1], "backoff between rounds, never after the last one")
    }

    /// GRE-584: consecutive batch requests are spaced by `pause`, so a 200-id fetch is twenty requests
    /// of about 50 quota units each, not one burst of 1,000 against Gmail's ~250 per second. No pause
    /// before the first request, and the pause also separates a retry round from the round before it.
    func testConsecutiveBatchRequestsArePaused() async throws {
        let log = Log()
        let ids = (0..<25).map { "id\($0)" }
        _ = try await GmailBatch.collectMetadata(
            ids: ids, maxRounds: 1,
            fetch: { chunk in
                await log.asked(chunk)
                return GmailBatch.MetadataParse(messages: chunk.map { self.meta($0) }, goneIDs: [])
            },
            sleep: { await log.slept($0) },
            pause: { await log.asked(["PAUSE"]) })
        let requests = await log.requests
        XCTAssertEqual(requests.map { $0 == ["PAUSE"] ? "pause" : "\($0.count)" }, ["10", "pause", "10", "pause", "5"])
    }

    /// A sleep after the final round buys nothing (nothing is fetched after it) and, at the live
    /// default, costs 16 s inside `syncNow`'s single-flight guard for a genuinely rate-limited id.
    func testTheFinalRoundDoesNotSleep() async throws {
        let log = Log()
        let batch = try await GmailBatch.collectMetadata(
            ids: ["slow"], maxRounds: 1,
            fetch: { _ in GmailBatch.MetadataParse(messages: [], goneIDs: []) },
            sleep: { await log.slept($0) })
        XCTAssertEqual(batch.missingIDs, ["slow"])
        let sleeps = await log.sleeps
        XCTAssertEqual(sleeps, [])
    }

    /// Gone only if Gmail said so for an id we asked about: a stray id in the parse is ignored.
    func testGoneIsLimitedToRequestedIDs() async throws {
        let batch = try await GmailBatch.collectMetadata(
            ids: ["a"],
            fetch: { _ in GmailBatch.MetadataParse(messages: [self.meta("a")], goneIDs: ["stranger"]) },
            sleep: { _ in })
        XCTAssertEqual(batch.goneIDs, [])
    }

    /// Chunks of `requestSize` (10 since GRE-584: smaller bursts of concurrent sub-requests).
    func testRequestsAreChunkedByRequestSize() async throws {
        let log = Log()
        let ids = (0..<85).map { "m\($0)" }
        _ = try await GmailBatch.collectMetadata(
            ids: ids,
            fetch: { ids in await log.asked(ids); return GmailBatch.MetadataParse(messages: ids.map(self.meta), goneIDs: []) },
            sleep: { _ in })
        let sizes = await log.requests.map(\.count)
        XCTAssertEqual(GmailBatch.requestSize, 10)
        XCTAssertEqual(sizes, [10, 10, 10, 10, 10, 10, 10, 10, 5])
    }
}

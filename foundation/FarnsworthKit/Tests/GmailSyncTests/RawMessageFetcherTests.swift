import XCTest
@testable import GmailSync
import GmailAPI

/// View Raw Source's fetch path (GRE-476). The interesting part is the decode: the API hands back
/// base64url because `GmailAPI` cannot see `Data(base64URLEncoded:)`, so a pass-through here would be
/// a silently broken viewer showing base64 instead of a message.
final class RawMessageFetcherTests: XCTestCase {
    /// Chosen so the ENCODED form contains both `-` and `_`, which is the only thing that separates
    /// base64url from base64. The first comment here named the plaintext's `+` and `/`, which are
    /// irrelevant: the two alphabets differ in their OUTPUT, not their input. `testTheEncodingIsReallyBase64URL`
    /// below asserts that property directly rather than trusting this note (review finding 7).
    private let message = """
        From: Ada <ada@example.com>\r
        To: lee@greystoneco.example\r
        Subject: =?utf-8?B?SGVsbG8=?=\r
        Content-Type: text/plain; charset=utf-8\r
        X-Probe: \u{00FF}\u{00FE}\u{00FD}?~}|{\r
        \r
        Body bytes chosen to force both base64url substitutions.
        """

    func testTheRawMessageComesBackDecoded() async throws {
        let api = FakeGmailAPI()
        api.rawMessages = ["m1": message]
        let raw = try await RawMessageFetcher(api: api).raw(messageID: "m1")
        XCTAssertEqual(raw, message)
        XCTAssertTrue(raw.contains("Subject: =?utf-8?B?SGVsbG8=?="),
                      "headers must survive verbatim; the point of the view is what actually arrived")
    }

    /// The API returns "" when the response carries no `raw`. An empty viewer is a better failure
    /// than an error for a read-only debugging view, so this must not throw.
    func testAnEmptyResponseIsEmptyRatherThanAnError() async throws {
        let api = FakeGmailAPI()
        api.rawMessages = ["m1": ""]
        let raw = try await RawMessageFetcher(api: api).raw(messageID: "m1")
        XCTAssertEqual(raw, "")
    }

    /// The fixture must actually exercise BOTH substitutions, or a `Data(base64Encoded:)` decoder
    /// could pass. Asserted on the encoded form rather than described in a comment.
    func testTheEncodingIsReallyBase64URL() {
        let encoded = Data(message.utf8).base64URLEncodedString()
        XCTAssertTrue(encoded.contains("-"), "the fixture never exercises the 62nd character")
        XCTAssertTrue(encoded.contains("_"), "the fixture never exercises the 63rd character")
    }

    /// A truncated or mangled `raw` field must be reported, not rendered as a blank document, which
    /// would read as "this message has no source" (review finding 8).
    func testMalformedBase64Throws() async {
        let api = FakeGmailAPI()
        api.rawMessages = ["m1": "not valid base64!!"]   // space and ! are outside the alphabet
        api.rawIsPrebase64 = true   // hand the fetcher this string verbatim, unencoded
        do {
            _ = try await RawMessageFetcher(api: api).raw(messageID: "m1")
            XCTFail("malformed base64url decoded silently")
        } catch is RawMessageFetcher.Undecodable {
        } catch { XCTFail("wrong error: \(error)") }
    }
}

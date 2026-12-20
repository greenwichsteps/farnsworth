import XCTest
@testable import GmailSync
import GmailAPI
import MailStore

final class AttachmentFetcherTests: XCTestCase {
    func testFetchDecodesBase64URLBytes() async throws {
        let api = FakeGmailAPI()
        // "hello" -> base64url "aGVsbG8"
        api.attachmentBodies["att-1"] = GmailMessagePart.PartBody(attachmentId: "att-1", size: 5, data: "aGVsbG8")
        let fetcher = AttachmentFetcher(api: api)
        let att = Attachment(id: "att-1", messageId: "m1", filename: "hi.txt", mimeType: "text/plain", size: 5)

        let bytes = try await fetcher.fetch(att)

        XCTAssertEqual(String(data: bytes, encoding: .utf8), "hello")
        // The fetcher must thread BOTH the attachment's messageId and id to the API (the endpoint is
        // /messages/{messageId}/attachments/{attachmentId}); assert both, not just the attachmentId.
        XCTAssertEqual(api.getAttachmentCalls.map(\.messageId), ["m1"])
        XCTAssertEqual(api.getAttachmentCalls.map(\.attachmentId), ["att-1"])
    }

    func testFetchThrowsWhenPartHasNoData() async throws {
        let api = FakeGmailAPI()
        api.attachmentBodies["att-2"] = GmailMessagePart.PartBody(attachmentId: "att-2", size: 0, data: nil)
        let fetcher = AttachmentFetcher(api: api)
        let att = Attachment(id: "att-2", messageId: "m1", filename: "empty")

        do {
            _ = try await fetcher.fetch(att)
            XCTFail("expected fetch to throw when the part has no data")
        } catch AttachmentFetcher.FetchError.noData {
            // expected
        }
    }
}

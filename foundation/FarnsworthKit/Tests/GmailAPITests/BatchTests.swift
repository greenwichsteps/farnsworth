import XCTest
@testable import GmailAPI

final class BatchTests: XCTestCase {
    func testRequestBodyContainsSubrequests() {
        let body = String(data: GmailBatch.requestBody(messageIDs: ["M1", "M2"], boundary: "B"), encoding: .utf8)!
        XCTAssertTrue(body.contains("--B"))
        XCTAssertTrue(body.contains("GET /gmail/v1/users/me/messages/M1?format=metadata"))
        XCTAssertTrue(body.contains("GET /gmail/v1/users/me/messages/M2?format=metadata"))
        XCTAssertTrue(body.contains("--B--"))
    }

    func testParseMetadataFromMultipart() {
        func part(_ id: String) -> String {
            """
            --B\r
            Content-Type: application/http\r
            \r
            HTTP/1.1 200 OK\r
            Content-Type: application/json\r
            \r
            {"id":"\(id)","threadId":"T\(id)","labelIds":["INBOX"]}\r
            """
        }
        // Note: a DIFFERENT boundary than the request's, to prove parsing is boundary-independent.
        let data = (part("M1") + "\r\n" + part("M2") + "\r\n--gmail_resp_boundary_xyz--\r\n").data(using: .utf8)!
        let metas = GmailBatch.parseMetadata(data)
        XCTAssertEqual(Set(metas.map(\.id)), ["M1", "M2"])
        XCTAssertEqual(metas.first(where: { $0.id == "M1" })?.threadId, "TM1")
    }
}

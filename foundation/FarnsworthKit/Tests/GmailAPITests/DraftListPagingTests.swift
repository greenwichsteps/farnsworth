import XCTest
@testable import GmailAPI

/// `listDrafts` follows `nextPageToken` (GRE-512 final review, C2). Unpaged, it saw only the newest
/// page, so an older draft reopened for editing could not resolve its draft id.
final class DraftListPagingTests: XCTestCase {
    func testEveryPageIsRead() async throws {
        let pages: [String?: String] = [
            nil: #"{"drafts":[{"id":"d1","message":{"id":"m1","threadId":"t1"}}],"nextPageToken":"p2"}"#,
            "p2": #"{"drafts":[{"id":"d2","message":{"id":"m2","threadId":"t2"}}],"nextPageToken":"p3"}"#,
            "p3": #"{"drafts":[{"id":"d3","message":{"id":"m3"}}]}"#,
        ]
        var asked: [String?] = []
        let refs = try await LiveGmailAPI.collectDraftPages { token in
            asked.append(token)
            return Data(try XCTUnwrap(pages[token]).utf8)
        }
        XCTAssertEqual(asked, [nil, "p2", "p3"])
        XCTAssertEqual(refs, [DraftRef(draftId: "d1", messageId: "m1", threadId: "t1"),
                              DraftRef(draftId: "d2", messageId: "m2", threadId: "t2"),
                              DraftRef(draftId: "d3", messageId: "m3", threadId: nil)])
    }

    /// GRE-518 item 1: a drafts listing whose server repeats its token must fail, not hang the caller.
    func testARepeatingDraftsServerThrowsInsteadOfHanging() async throws {
        var asked = 0
        do {
            _ = try await LiveGmailAPI.collectDraftPages { _ in
                asked += 1
                return Data(#"{"drafts":[{"id":"d\#(asked)"}],"nextPageToken":"same"}"#.utf8)
            }
            XCTFail("expected pagingStalled")
        } catch GmailError.pagingStalled {}
        XCTAssertEqual(asked, 2, "the second answer names the token already followed, so it stops there")
    }

    func testAnAccountWithNoDraftsIsEmpty() async throws {
        let empty = try await LiveGmailAPI.collectDraftPages { _ in Data("{}".utf8) }
        XCTAssertEqual(empty, [])
        let noBody = try await LiveGmailAPI.collectDraftPages { _ in Data() }
        XCTAssertEqual(noBody, [])
    }
}

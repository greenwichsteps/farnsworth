import XCTest
@testable import GmailAPI

/// The first sync wants the newest 2,000 ids and used to list the WHOLE mailbox to get them: 269 pages
/// on the founder's 134k-message account (GRE-536). The listing now stops at its limit.
final class MessageListLimitTests: XCTestCase {
    /// Four pages of 500 on offer; a limit of 1,200 reads three and returns exactly 1,200, newest first.
    func testAListingStopsOnceItHasItsLimit() async throws {
        var asked: [String?] = []
        let ids = try await LiveGmailAPI.collectMessageIDPages(limit: 1_200) { token, _ in
            asked.append(token)
            let n = ["": 0, "p2": 1, "p3": 2, "p4": 3][token ?? ""]!
            let page = (0..<500).map { #"{"id":"m\#(n * 500 + $0)"}"# }.joined(separator: ",")
            return Data(#"{"messages":[\#(page)],"nextPageToken":"p\#(n + 2)"}"#.utf8)
        }
        XCTAssertEqual(asked, [nil, "p2", "p3"], "the fourth page is never asked for")
        XCTAssertEqual(ids.count, 1_200)
        XCTAssertEqual(ids.first, "m0")
        XCTAssertEqual(ids.last, "m1199")
    }

    /// Each request asks Gmail for no more than it still needs (maxResults), up to Gmail's 500.
    func testEachPageAsksForOnlyWhatIsStillNeeded() async throws {
        var sizes: [Int] = []
        _ = try await LiveGmailAPI.collectMessageIDPages(limit: 700) { token, maxResults in
            sizes.append(maxResults)
            let start = token == nil ? 0 : 500
            let page = (0..<maxResults).map { #"{"id":"m\#(start + $0)"}"# }.joined(separator: ",")
            return Data(#"{"messages":[\#(page)],"nextPageToken":"next\#(start)"}"#.utf8)
        }
        XCTAssertEqual(sizes, [500, 200])
    }

    /// No limit (the backfill's listing) still reads to the end, and a mailbox smaller than the limit
    /// returns what there is.
    func testNoLimitReadsEverythingAndASmallMailboxReturnsWhatThereIs() async throws {
        let pages: [String?: String] = [nil: #"{"messages":[{"id":"a"}],"nextPageToken":"p2"}"#,
                                        "p2": #"{"messages":[{"id":"b"}]}"#]
        let all = try await LiveGmailAPI.collectMessageIDPages(limit: nil) { token, _ in Data(pages[token]!.utf8) }
        XCTAssertEqual(all, ["a", "b"])
        let few = try await LiveGmailAPI.collectMessageIDPages(limit: 2_000) { token, _ in Data(pages[token]!.utf8) }
        XCTAssertEqual(few, ["a", "b"])
    }
}

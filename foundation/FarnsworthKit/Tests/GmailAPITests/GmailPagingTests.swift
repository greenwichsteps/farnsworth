import XCTest
@testable import GmailAPI

/// The one `nextPageToken` loop every list endpoint shares (GRE-518 item 1). Before it, four copies of
/// the loop had no guard: a Gmail response that handed back a token it had already given would have
/// looped forever, in `history` and the full-sync listing as well as in `listDrafts`.
final class GmailPagingTests: XCTestCase {
    /// A fake server: the token each page returns, keyed by the token it was asked with.
    private func run(_ next: [String?: String?], maxPages: Int = GmailPaging.maxPages) async throws -> [String?] {
        var asked: [String?] = []
        try await GmailPaging.forEachPage(maxPages: maxPages) { token in
            asked.append(token)
            return try XCTUnwrap(next[token], "asked for a page the fake does not have: \(String(describing: token))")
        }
        return asked
    }

    func testEveryPageIsFollowedToTheEnd() async throws {
        let asked = try await run([nil: "p2", "p2": "p3", "p3": String?.none])
        XCTAssertEqual(asked, [nil, "p2", "p3"])
    }

    /// Runs `next` expecting a stall, and returns how many pages it fetched before stopping. The count is
    /// the real assertion: the cap would ALSO end a repeating listing with `pagingStalled`, only 5,000
    /// fetches later, so a test that checked the error alone would pass with the repeat guard deleted.
    private func fetchesBeforeStall(_ next: [String?: String]) async throws -> Int {
        var fetched = 0
        do {
            try await GmailPaging.forEachPage { token in
                fetched += 1
                return try XCTUnwrap(next[token])
            }
            XCTFail("expected pagingStalled")
        } catch GmailError.pagingStalled {}
        return fetched
    }

    /// The hang itself: a server that answers every page with the same token.
    func testARepeatedTokenStopsTheLoopInsteadOfSpinning() async throws {
        let fetched = try await fetchesBeforeStall([nil: "p2", "p2": "p2"])
        XCTAssertEqual(fetched, 2, "the second page names a token already followed; stop there")
    }

    /// A cycle longer than one page is the same hazard.
    func testACycleOfTokensStopsToo() async throws {
        let fetched = try await fetchesBeforeStall([nil: "a", "a": "b", "b": "a"])
        XCTAssertEqual(fetched, 3)
    }

    /// Distinct tokens forever: only the cap can stop it.
    func testTheCapStopsANeverEndingListing() async throws {
        var asked = 0
        do {
            try await GmailPaging.forEachPage(maxPages: 5) { _ in
                asked += 1
                return "p\(asked)"
            }
            XCTFail("running past the cap must throw")
        } catch GmailError.pagingStalled {}
        XCTAssertEqual(asked, 5, "exactly the cap's pages are fetched, and no more")
    }

    /// An empty token is not a page to ask for. Treated as the end rather than looped on.
    func testAnEmptyTokenEndsTheListing() async throws {
        let asked = try await run([nil: "p2", "p2": ""])
        XCTAssertEqual(asked, [nil, "p2"])
    }

    func testTheStallIsRetryable() {
        XCTAssertTrue(GmailError.pagingStalled.isRetryable, "a stalled listing is Gmail's hiccup; the next sync tries again")
    }

    /// Encoded with the strict unreserved set. `urlQueryAllowed` would pass `&` and `=`, which split the
    /// query, and `+`, which a server decodes as a space.
    /// Review 2026-09-28 (C6, pre-existing): the search query used `urlQueryAllowed`, so `&` split it
    /// ("AT&T" searched for "AT") and `+` arrived as a space ("a+b@x.com" searched for "a b@x.com").
    func testASearchQueryIsEncodedStrictly() {
        XCTAssertEqual(LiveGmailAPI.searchPath(query: "AT&T a+b@x.com is:unread", maxResults: 50, pageToken: nil),
                       "/messages?q=AT%26T%20a%2Bb%40x.com%20is%3Aunread&maxResults=50")
        XCTAssertEqual(LiveGmailAPI.searchPath(query: "x", maxResults: 1, pageToken: "p2"),
                       "/messages?q=x&maxResults=1&pageToken=p2")
    }

    /// The label reconciliation's listing (2026-12-10): Spam and Trash asked for, the label id encoded.
    func testALabelListingAsksForSpamAndTrashAndEncodesTheLabel() {
        XCTAssertEqual(LiveGmailAPI.labelListPath(labelId: "CATEGORY_UPDATES", includeSpamTrash: true,
                                                  maxResults: 500, pageToken: nil),
                       "/messages?labelIds=CATEGORY_UPDATES&includeSpamTrash=true&maxResults=500")
        XCTAssertEqual(LiveGmailAPI.labelListPath(labelId: "Label 1&x", includeSpamTrash: true,
                                                  maxResults: 500, pageToken: "p2"),
                       "/messages?labelIds=Label%201%26x&includeSpamTrash=true&maxResults=500&pageToken=p2")
    }

    func testTheTokenIsPercentEncodedStrictly() {
        XCTAssertEqual(GmailPaging.tokenParameter(nil), "")
        XCTAssertEqual(GmailPaging.tokenParameter("09182736450abc"), "&pageToken=09182736450abc")
        XCTAssertEqual(GmailPaging.tokenParameter("a+b/c=d&e"), "&pageToken=a%2Bb%2Fc%3Dd%26e")
    }
}

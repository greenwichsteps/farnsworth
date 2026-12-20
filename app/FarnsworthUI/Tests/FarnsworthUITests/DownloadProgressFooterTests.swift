import XCTest
import MailStore
@testable import FarnsworthUI

/// The sidebar's "Downloading mail" line (founder, 2026-11-10).
final class DownloadProgressFooterTests: XCTestCase {
    private let accounts = [Account(id: "a", email: "lee@example.com", sortIndex: 0),
                            Account(id: "b", email: "wang@example.com", sortIndex: 1)]

    func testNothingDownloadingShowsNothing() {
        XCTAssertNil(DownloadProgressFooter.summary([:], accounts: accounts))
    }

    /// Live: the listing took about 2 minutes, with nothing in the sidebar. Started and still listing
    /// shows the line without a percentage.
    func testStillListingSaysSoWithoutAPercentage() throws {
        let s = try XCTUnwrap(DownloadProgressFooter.summary(["a": BackfillProgress(done: 0, total: 0)], accounts: accounts))
        XCTAssertEqual(s.line, "Downloading mail…")
        XCTAssertNil(s.fraction)
    }

    /// Below 10% one decimal, so a big mailbox does not read "0%" for its first stretch.
    func testSmallPercentagesShowATenth() {
        XCTAssertEqual(DownloadProgressFooter.percentText(250.0 / 135_000.0), 0.1.formatted(.number.precision(.fractionLength(1))) + "%")
        XCTAssertEqual(DownloadProgressFooter.percentText(0.0), 0.0.formatted(.number.precision(.fractionLength(1))) + "%")
        XCTAssertEqual(DownloadProgressFooter.percentText(0.0999), 9.9.formatted(.number.precision(.fractionLength(1))) + "%")
        XCTAssertEqual(DownloadProgressFooter.percentText(0.1), "10%")
    }

    func testOneAccountShowsItsPercentageRoundedDown() throws {
        let s = try XCTUnwrap(DownloadProgressFooter.summary(["a": BackfillProgress(done: 26_560, total: 135_000)],
                                                              accounts: accounts))
        XCTAssertEqual(s.line, "Downloading mail · 19%")
        XCTAssertEqual(try XCTUnwrap(s.fraction), 26_560.0 / 135_000.0, accuracy: 0.0001)
        XCTAssertEqual(s.detail, "lee@example.com: \(26_560.formatted()) of \(135_000.formatted())")
    }

    /// Several accounts: one line across all of them, each account's counts in the tooltip, in
    /// sidebar order.
    func testSeveralAccountsShareOneLine() throws {
        let s = try XCTUnwrap(DownloadProgressFooter.summary(["b": BackfillProgress(done: 50, total: 100),
                                                               "a": BackfillProgress(done: 150, total: 300)],
                                                              accounts: accounts))
        XCTAssertEqual(s.line, "Downloading mail · 50%")
        XCTAssertEqual(s.detail.components(separatedBy: "\n").map { $0.components(separatedBy: ":").first! },
                       ["lee@example.com", "wang@example.com"])
    }

    /// After Gmail lost an account's history, the pass re-checks the mail already here rather than
    /// downloading it (founder, 2026-12-10: "change it to Updating mail").
    func testRecheckingStoredMailSaysUpdating() throws {
        let s = try XCTUnwrap(DownloadProgressFooter.summary(["a": BackfillProgress(done: 30, total: 120, updating: true)],
                                                              accounts: accounts))
        XCTAssertEqual(s.line, "Updating mail · 25%")
        let listing = try XCTUnwrap(DownloadProgressFooter.summary(["a": BackfillProgress(done: 0, total: 0, updating: true)],
                                                                    accounts: accounts))
        XCTAssertEqual(listing.line, "Updating mail…")
    }

    /// One account updating while another downloads for the first time: the download is the news.
    func testADownloadAnywhereSaysDownloading() throws {
        let s = try XCTUnwrap(DownloadProgressFooter.summary(["a": BackfillProgress(done: 30, total: 120, updating: true),
                                                               "b": BackfillProgress(done: 10, total: 80)],
                                                              accounts: accounts))
        XCTAssertTrue(s.line.hasPrefix("Downloading mail"), s.line)
    }

    /// Done can run past total (mail arriving mid-pass); the line never says more than 100%.
    func testNeverPastAHundred() throws {
        let s = try XCTUnwrap(DownloadProgressFooter.summary(["a": BackfillProgress(done: 120, total: 100)],
                                                              accounts: accounts))
        XCTAssertEqual(s.line, "Downloading mail · 100%")
        XCTAssertFalse(s.line.contains("\u{2014}"))
    }
}

/// The reading pane's loading line says when it is taking a while (2026-11-10 review).
final class LoadingBodyLineTests: XCTestCase {
    func testTheLineSaysWhenItIsSlow() {
        XCTAssertEqual(LoadingBodyLine.text(slow: false), "Loading from Gmail…")
        XCTAssertTrue(LoadingBodyLine.text(slow: true).hasPrefix("Still loading"))
        XCTAssertFalse(LoadingBodyLine.text(slow: true).contains("\u{2014}"))
        XCTAssertEqual(LoadingBodyLine.slowAfter, .seconds(8))
    }
}

import XCTest
import MailStore
@testable import FarnsworthUI

/// GRE-519 item 2, measured before building: what does one page cost at the first and the last
/// auto-loaded limit, on a real store? Opt-in, like `ReadingPaneTimingProbeTests`.
///
///     FARNSWORTH_TIMING_STORE=<copy of mail.sqlite> swift test --package-path app/FarnsworthUI --filter PagingCostProbe
final class PagingCostProbeTests: XCTestCase {
    func testTimeOnePageAtEachLimit() async throws {
        guard let path = ProcessInfo.processInfo.environment["FARNSWORTH_TIMING_STORE"] else {
            throw XCTSkip("set FARNSWORTH_TIMING_STORE to a COPY of a real mail.sqlite")
        }
        let store = try MailStore.onDisk(at: URL(fileURLWithPath: path), queue: .ephemeral())
        let accounts = Set(try await store.accounts().map(\.id))
        var lines: [String] = []
        func time(_ name: String, _ body: () async throws -> Int) async rethrows {
            let start = ContinuousClock.now
            let n = try await body()
            let d = ContinuousClock.now - start
            let ms = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
            lines.append(String(format: "%-40@ %6d rows  %8.1f ms", name as NSString, n, ms))
        }
        for limit in [301, 3301] {
            try await time("inbox threads limit \(limit)") {
                try await store.threadSummaries(inLabel: "INBOX", accounts: accounts, limit: limit).count
            }
            try await time("all mail threads limit \(limit)") {
                try await store.threadSummariesAllMail(accounts: accounts, limit: limit).count
            }
            try await time("sent threads limit \(limit)") {
                try await store.threadSummaries(inLabel: "SENT", accounts: accounts, limit: limit).count
            }
        }
        // The whole auto-load walk a sparse filter can drive: 11 pages, each re-read from the top.
        try await time("all mail walk, 11 pages") {
            var total = 0
            for page in 1...11 { total += try await store.threadSummariesAllMail(accounts: accounts, limit: 300 * page + 1).count }
            return total
        }
        print("GRE-519 PAGING COST\n" + lines.joined(separator: "\n"))
    }
}

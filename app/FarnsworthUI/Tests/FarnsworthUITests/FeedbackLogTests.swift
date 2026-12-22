import XCTest
import OSLog
@testable import FarnsworthUI

/// GRE-580: the log a tester may attach carries Farnsworth's own lines with only their PUBLIC arguments
/// and plain numbers. Rebuilt from the format string's placeholders, never from `composedMessage`, so a
/// string logged with default privacy cannot leave even on a Mac where private logging is turned on.
final class FeedbackLogTests: XCTestCase {
    private typealias P = FeedbackLog.Piece

    func testPublicStringsAndNumbersStayEverythingElseIsPrivate() {
        let pieces: [P] = [
            P(literal: "start ", placeholder: "%{public}s", category: .string, value: "PUBLIC"),
            P(literal: " mid ", placeholder: "%s", category: .string, value: "DEFAULT"),
            P(literal: " n ", placeholder: "%ld", category: .int, value: "42"),
            P(literal: " h ", placeholder: "%{private,mask.hash}s", category: .string, value: "HASHED"),
            P(literal: " p ", placeholder: "%{private}ld", category: .int, value: "7"),
            P(literal: " s ", placeholder: "%{sensitive}f", category: .double, value: "1.5"),
            P(literal: " d ", placeholder: "%{public}.2f", category: .double, value: "2.50"),
            P(literal: " u ", placeholder: "%lu", category: .uint, value: "9"),
            P(literal: " b ", placeholder: "%{public}@", category: .data, value: "DATA"),
            P(literal: " x ", placeholder: "%@", category: .undefined, value: "OBJECT"),
            P(literal: " end", placeholder: "", category: .undefined, value: nil),
        ]
        XCTAssertEqual(FeedbackLog.render(pieces),
                       "start PUBLIC mid <private> n 42 h <private> p <private> s <private> d 2.50 u 9 b <private> x <private> end")
    }

    /// Review I1: a value logged `.public` by mistake still loses an address or a link.
    func testAnAddressOrALinkInsideAPublicValueIsPrivate() {
        let pieces: [P] = [
            P(literal: "Gmail: ", placeholder: "%{public}s", category: .string,
              value: "Invalid To header: lee@example.com, see https://support.google.com/mail?x=1 or www.example.org/a"),
            P(literal: " id ", placeholder: "%{public}s", category: .string, value: "acct-1 mailto:a@b.co"),
            P(literal: "", placeholder: "", category: .undefined, value: nil),
        ]
        let line = FeedbackLog.render(pieces)
        XCTAssertEqual(line, "Gmail: Invalid To header: <private>, see <private> or <private> id acct-1 <private>")
        XCTAssertFalse(line.contains("@"))
        XCTAssertFalse(line.contains("google"))
    }

    /// Re-review M5: a huge kept value is cut before scrubbing, so it cannot stall.
    func testAHugeValueIsCutAndFast() {
        let huge = String(repeating: "a@b ", count: 10_000)
        let start = Date()
        let out = FeedbackLog.render([P(literal: "", placeholder: "%{public}s", category: .string, value: huge)])
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        XCTAssertTrue(out.hasSuffix("<truncated>"))
        XCTAssertLessThanOrEqual(out.count, FeedbackLog.maxValueLength + "<truncated>".count)
    }

    /// Security review: the cut never leaves part of an address or a link behind.
    func testTheCutNeverLeavesPartOfAnAddressOrALink() {
        let limit = FeedbackLog.maxValueLength
        for secret in ["someone.private@example-domain.com", "https://example.com/private/path?token=abc"] {
            // The secret straddles the limit: it starts 10 characters before it.
            let value = String(repeating: "x ", count: (limit - 10) / 2) + secret + String(repeating: " y", count: 500)
            XCTAssertGreaterThan(value.count, 5_000 - 1_000)
            let out = FeedbackLog.render([P(literal: "", placeholder: "%{public}s", category: .string, value: value)])
            XCTAssertTrue(out.hasSuffix("<truncated>"), secret)
            for piece in [String(secret.prefix(5)), String(secret.prefix(8)), "@", "://", "example"] {
                XCTAssertFalse(out.contains(piece), "\(secret): \(piece) survived")
            }
        }
        // One long token with no delimiter at all: nothing of it is kept.
        let token = String(repeating: "a", count: 4_995) + "@example.com"
        let out = FeedbackLog.render([P(literal: "", placeholder: "%{public}s", category: .string, value: token)])
        XCTAssertEqual(out, "<truncated>")
    }

    func testAPublicPlaceholderWithNoValueIsPrivateNotEmpty() {
        XCTAssertEqual(FeedbackLog.render([P(literal: "a ", placeholder: "%{public}s", category: .string, value: nil)]),
                       "a <private>")
    }

    func testTheNewestLinesAreKeptWithinTheCaps() {
        let lines = (1...10).map { "line \($0)" }
        XCTAssertEqual(FeedbackLog.capped(lines, maxLines: 3, maxBytes: 1000), "line 8\nline 9\nline 10")
        XCTAssertEqual(FeedbackLog.capped(lines, maxLines: 10, maxBytes: 14), "line 9\nline 10")
        XCTAssertEqual(FeedbackLog.capped([], maxLines: 10, maxBytes: 100), "")
    }

    /// The real store, in this process: a public marker comes back, the private value never does, and a
    /// line from another subsystem is not read.
    func testTheRealLogKeepsOnlyFarnsworthsPublicArguments() async throws {
        let marker = "fw580-\(UUID().uuidString.prefix(8))"
        let secret = "SECRET-\(UUID().uuidString.prefix(8))"
        let other = "OTHER-\(UUID().uuidString.prefix(8))"
        let start = Date().addingTimeInterval(-1)
        Logger(subsystem: "com.greenwichsteps.farnsworth", category: "feedback-test")
            .info("probe \(marker, privacy: .public) holds \(secret) count \(3)")
        Logger(subsystem: "com.example.other", category: "x").info("\(other, privacy: .public)")

        var text = ""
        for _ in 0..<100 {   // up to 10 s for the unified log to show the line
            text = try XCTUnwrap(FeedbackLog.collect(since: start))
            if text.contains(marker) { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.contains(marker) })
        XCTAssertTrue(line.hasSuffix("feedback-test: probe \(marker) holds <private> count 3"), String(line))
        XCTAssertFalse(text.contains(secret))
        XCTAssertFalse(text.contains(other))
    }
}

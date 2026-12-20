import XCTest
@testable import FarnsworthUI

/// Crash reports for Feedback and the prompt after a crash (2026-11-11). The fixture is a real report
/// macOS wrote for a throwaway program that crashed on an out-of-range index.
final class CrashReportsTests: XCTestCase {
    private var fixture: Data {
        get throws {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/sample-crash.ips")
            return try Data(contentsOf: url)
        }
    }

    func testTheSummaryHasTheCauseAndTheCrashedStack() throws {
        let summary = try XCTUnwrap(CrashReports.summarize(try fixture))
        XCTAssertTrue(summary.contains("Exception: EXC_BREAKPOINT (SIGTRAP)"), summary)
        XCTAssertTrue(summary.contains("Termination: Trace/BPT trap: 5"), summary)
        XCTAssertTrue(summary.contains("Crashed thread 0 (com.apple.main-thread):"), summary)
        XCTAssertTrue(summary.contains("level3(_:)  fwcrashprobe.swift:1"), "our own frame, with its line:\n\(summary)")
        XCTAssertTrue(summary.contains("macOS: macOS 27.2"), summary)
        XCTAssertLessThan(summary.utf16.count, 8_000, "a summary, not the whole report")
        XCTAssertFalse(summary.contains("/Users/"), "no paths at all, masked or not")
    }

    func testNotACrashReportGivesNothing() {
        XCTAssertNil(CrashReports.summarize(Data("hello\nworld".utf8)))
        XCTAssertNil(CrashReports.summarize(Data()))
    }

    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func write(_ name: String, in dir: URL, age: TimeInterval) throws {
        let url = dir.appendingPathComponent(name)
        try try fixture.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    /// The newest of this app's own reports, recent, not already sent or offered; another app's never.
    func testOnlyThisAppsNewestRecentUnsentReport() throws {
        let dir = try folder()
        try write("Farnsworth-2026-11-01-100000.ips", in: dir, age: 3_600 * 30)
        try write("Farnsworth-2026-11-02-100000.ips", in: dir, age: 3_600)
        try write("OtherApp-2026-11-02-110000.ips", in: dir, age: 60)
        try write("Farnsworth-2026-10-01-100000.ips", in: dir, age: 3_600 * 24 * 40)
        let newest = try XCTUnwrap(CrashReports.newest(in: dir))
        XCTAssertEqual(newest.fileName, "Farnsworth-2026-11-02-100000.ips")
        let next = try XCTUnwrap(CrashReports.newest(in: dir, excluding: ["Farnsworth-2026-11-02-100000.ips"]))
        XCTAssertEqual(next.fileName, "Farnsworth-2026-11-01-100000.ips", "a sent report is skipped")
        XCTAssertNil(CrashReports.newest(in: dir, excluding: ["Farnsworth-2026-11-02-100000.ips",
                                                              "Farnsworth-2026-11-01-100000.ips"]),
                     "a report older than 14 days is not offered")
    }
}

/// The launch prompt asks once per crash report, and never about one already sent.
final class CrashPromptTests: XCTestCase {
    private func ledger() -> CrashLedger {
        let name = "crash-prompt-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return CrashLedger(defaults: UserDefaults(suiteName: name)!)
    }

    func testEachReportIsOfferedOnceAndASentOneNever() {
        let book = ledger()
        let all = ["Farnsworth-a.ips", "Farnsworth-b.ips"]
        let find: (Set<String>) -> CrashReports.Report? = { skip in
            all.first { !skip.contains($0) }.map { CrashReports.Report(fileName: $0, date: Date(), summary: "s") }
        }
        book.markSent("Farnsworth-a.ips")
        XCTAssertEqual(CrashPrompt.next(ledger: book, find: find)?.fileName, "Farnsworth-b.ips")
        XCTAssertNil(CrashPrompt.next(ledger: book, find: find), "the same crash was asked about twice")
        XCTAssertFalse(CrashPrompt.message.contains("\u{2014}"))
    }
}

final class CrashSummaryScrubTests: XCTestCase {
    /// The crash summary goes through the log's scrubber, as the rest of Feedback does.
    func testTheSummaryIsScrubbed() throws {
        let header = #"{"name":"Farnsworth","app_version":"0.1.0","build_version":"1","timestamp":"t","os_version":"macOS 27"}"#
        let body = #"{"exception":{"type":"EXC_CRASH","signal":"SIGABRT"},"asi":{"libswiftCore.dylib":["Fatal error: ada@example.com"]},"faultingThread":0,"threads":[{"frames":[]}],"usedImages":[]}"#
        let summary = try XCTUnwrap(CrashReports.summarize(Data((header + "\n" + body).utf8)))
        XCTAssertEqual(summary.contains("ada@example.com"), FeedbackLog.scrubbed("ada@example.com").contains("ada@example.com"),
                       "the summary was not scrubbed the way the log is")
    }
}

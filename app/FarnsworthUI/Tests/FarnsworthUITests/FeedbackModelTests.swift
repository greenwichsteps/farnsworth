import XCTest
import AppKit
@testable import FarnsworthUI

/// GRE-580: the Send Feedback form. What it lets through, what it shows, and what it sends.
@MainActor
final class FeedbackModelTests: XCTestCase {
    private actor RecordingSender: FeedbackSending {
        var answer: FeedbackSendResult
        var sent: [FeedbackReport] = []
        init(_ answer: FeedbackSendResult) { self.answer = answer }
        func send(_ report: FeedbackReport) async -> FeedbackSendResult { sent.append(report); return answer }
        func setAnswer(_ a: FeedbackSendResult) { answer = a }
    }

    static let png: Data = {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 6, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }()
    static let jpeg: Data = NSBitmapImageRep(data: png)!.representation(using: .jpeg, properties: [:])!

    private static let facts = FeedbackModel.Facts(appVersion: "0.1.0", appBuild: "7",
                                                   macOS: "Version 15.6 (Build 24G84)", accounts: 2,
                                                   token: "3f2a9c1e-6b7d-4e8f-9a0b-1c2d3e4f5a6b")

    private func model(_ sender: RecordingSender, log: String? = "09:00:00.000 sync: done") async -> FeedbackModel {
        let m = FeedbackModel(sender: sender, facts: { Self.facts }, readLog: { log })
        await m.refreshFacts()
        return m
    }

    func testSendNeedsWhatHappened() async {
        let m = await model(RecordingSender(.sent))
        XCTAssertFalse(m.canSend)
        m.what = "   \n "
        XCTAssertFalse(m.canSend)
        m.what = "It jumped."
        XCTAssertTrue(m.canSend)
        m.what = String(repeating: "x", count: 5_001)
        XCTAssertFalse(m.canSend, "over the Worker's 5,000")
        m.what = String(repeating: "\u{1F600}", count: 2_501)
        XCTAssertFalse(m.canSend, "2,501 emoji are 5,002 UTF-16 units, which the Worker refuses")
        m.what = String(repeating: "\u{1F600}", count: 2_500)
        XCTAssertTrue(m.canSend)
        XCTAssertFalse(m.tooLong)
        m.expected = String(repeating: "x", count: 5_001)
        XCTAssertFalse(m.canSend)
        XCTAssertTrue(m.tooLong)
    }

    func testContactNeedsAnAddressOnlyWhenTicked() async {
        let m = await model(RecordingSender(.sent))
        m.what = "It jumped."
        m.contact = "junk"
        XCTAssertTrue(m.canSend, "the field is ignored while the box is off")
        m.mayContact = true
        XCTAssertFalse(m.canSend)
        m.contact = " tester@example.com "
        XCTAssertTrue(m.canSend)
    }

    func testItSendsExactlyTheFormAndTheFactsNothingElse() async throws {
        let sender = RecordingSender(.sent)
        let m = await model(sender)
        m.what = "It jumped."
        m.expected = "It stays."
        await m.send()
        let sent = await sender.sent
        let id = try XCTUnwrap(sent.first?.reportId)
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(sent, [FeedbackReport(reportId: id, token: Self.facts.token, what: "It jumped.", expected: "It stays.",
                                             contact: nil, appVersion: "0.1.0", appBuild: "7",
                                             macOS: "Version 15.6 (Build 24G84)", accounts: 2, logs: nil,
                                             screenshot: nil)])
    }

    func testTheContactAndLogGoOnlyWhenTicked() async {
        let sender = RecordingSender(.sent)
        let m = await model(sender)
        m.what = "x"
        m.contact = "tester@example.com"
        await m.setIncludeLogs(true)
        await m.setIncludeLogs(false)
        await m.send()
        var sent = await sender.sent
        XCTAssertNil(sent.last?.contact)
        XCTAssertNil(sent.last?.logs)

        m.what = "y"
        m.mayContact = true
        m.contact = "tester@example.com"
        await m.setIncludeLogs(true)
        await m.send()
        sent = await sender.sent
        XCTAssertEqual(sent.last?.contact, "tester@example.com")
        XCTAssertEqual(sent.last?.logs, "09:00:00.000 sync: done")
    }

    func testAnUnreadableOrEmptyLogSendsNone() async {
        for log in [nil, ""] as [String?] {
            let sender = RecordingSender(.sent)
            let m = await model(sender, log: log)
            m.what = "x"
            await m.setIncludeLogs(true)
            XCTAssertTrue(m.canSend)
            await m.send()
            let sent = await sender.sent
            XCTAssertNil(sent.last?.logs)
        }
    }

    func testThePreviewShowsEverySentValue() async throws {
        let m = await model(RecordingSender(.sent))
        m.what = "It jumped."
        m.mayContact = true
        m.contact = "tester@example.com"
        await m.setIncludeLogs(true)
        m.attach(data: Self.png, name: "shot.png")
        let preview = m.preview
        for part in ["It jumped.", "0.1.0 (7)", "Version 15.6 (Build 24G84)", "Accounts: 2", Self.facts.token,
                     "tester@example.com", "shot.png", "09:00:00.000 sync: done"] {
            XCTAssertTrue(preview.contains(part), part)
        }
        let report = try XCTUnwrap(m.report())
        XCTAssertEqual(report.screenshot?.type, .png)
    }

    func testAFailureKeepsTheFormAndSaysWhy() async {
        let sender = RecordingSender(.offline)
        let m = await model(sender)
        m.what = "It jumped."
        await m.send()
        XCTAssertEqual(m.phase, .failed(.offline))
        XCTAssertEqual(m.what, "It jumped.")
        XCTAssertEqual(m.failureMessage, "You're offline. Your report is still here; send it when you're connected.")
        await sender.setAnswer(.rateLimited)
        await m.send()
        XCTAssertEqual(m.failureMessage, "Too many reports just now. Try again later.")
        await sender.setAnswer(.unconfirmed)
        await m.send()
        XCTAssertEqual(m.failureMessage,
                       "Couldn't confirm the report was received. It may have arrived. Trying again without changes won't send it twice.")
        await sender.setAnswer(.failed)
        await m.send()
        XCTAssertEqual(m.failureMessage, "Your report could not be sent. Try again in a moment.")
        await sender.setAnswer(.sent)
        await m.send()
        XCTAssertEqual(m.phase, .sent)
        XCTAssertNil(m.failureMessage)
    }

    func testSuccessClearsTheForm() async {
        let m = await model(RecordingSender(.sent))
        m.what = "x"; m.expected = "y"; m.mayContact = true; m.contact = "t@example.com"
        m.attach(data: Self.jpeg, name: "a.jpg")
        await m.send()
        XCTAssertEqual(m.phase, .sent)
        XCTAssertEqual(m.what, ""); XCTAssertEqual(m.expected, ""); XCTAssertFalse(m.mayContact)
        XCTAssertEqual(m.contact, ""); XCTAssertNil(m.screenshot); XCTAssertFalse(m.includeLogs)
        m.startAnother()
        XCTAssertEqual(m.phase, .editing)
    }

    func testARefusedPictureSaysWhyAndAttachesNothing() async {
        let m = await model(RecordingSender(.sent))
        m.attach(data: Data("GIF89a".utf8), name: "a.gif")
        XCTAssertNil(m.screenshot)
        XCTAssertEqual(m.screenshotError, "That file is not a PNG or JPEG picture.")
        m.attach(data: Self.jpeg, name: "a.jpg")
        XCTAssertNil(m.screenshotError)
        XCTAssertNotNil(m.screenshot)
    }
}

@MainActor
final class FeedbackModelReviewTests: XCTestCase {
    /// Answers only when released, so a test can act while a send is in flight.
    private actor GatedSender: FeedbackSending {
        var answers: [FeedbackSendResult]
        var sent: [FeedbackReport] = []
        init(_ answers: [FeedbackSendResult]) { self.answers = answers }
        func send(_ report: FeedbackReport) async -> FeedbackSendResult {
            sent.append(report)
            try? await Task.sleep(nanoseconds: 300_000_000)
            return answers.isEmpty ? .sent : answers.removeFirst()
        }
    }

    private func model(_ sender: some FeedbackSending) async -> FeedbackModel {
        let m = FeedbackModel(sender: sender, facts: {
            .init(appVersion: "1", appBuild: "1", macOS: "m", accounts: 1, token: "3f2a9c1e-6b7d-4e8f-9a0b-1c2d3e4f5a6b")
        }, readLog: { nil })
        await m.refreshFacts()
        m.what = "x"
        return m
    }

    /// M7: Try Again resends the SAME report id, so the Worker stores it once; a new report gets a new id.
    func testTryAgainKeepsTheReportIdAndANewReportGetsANewOne() async {
        let sender = GatedSender([.unconfirmed, .sent, .sent])
        let m = await model(sender)
        await m.send()
        await m.send()
        m.what = "another"
        await m.send()
        let ids = await sender.sent.map(\.reportId)
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(ids[0], ids[1])
        XCTAssertNotEqual(ids[1], ids[2])
    }

    /// Re-review M2: an edit after an unconfirmed send is a new report, with a new id.
    func testAnEditAfterAnUnconfirmedSendGetsANewId() async {
        let sender = GatedSender([.unconfirmed, .sent])
        let m = await model(sender)
        await m.send()
        m.what = "x, and more"
        await m.send()
        let ids = await sender.sent.map(\.reportId)
        XCTAssertNotEqual(ids[0], ids[1])
    }

    /// A sender whose every answer the test releases by hand, so the order of the answers is the test's,
    /// not the clock's (a fixed-latency fake made this test fail on GitHub's macOS 26 runner).
    private actor HeldSender: FeedbackSending {
        private var held: [CheckedContinuation<FeedbackSendResult, Never>] = []
        func send(_ report: FeedbackReport) async -> FeedbackSendResult {
            await withCheckedContinuation { held.append($0) }
        }
        var calls: Int { held.count }
        func answer(_ call: Int, _ result: FeedbackSendResult) { held[call].resume(returning: result) }
    }

    /// Re-review M1: Cancel, then Send again at once; the first send's late answer must not touch the second.
    func testACancelledSendsLateAnswerDoesNotResetANewerSend() async throws {
        let sender = HeldSender()
        let m = await model(sender)
        m.beginSend()
        try await waitUntil { await sender.calls == 1 }
        m.cancelSend()
        m.beginSend()
        try await waitUntil { await sender.calls == 2 }
        XCTAssertEqual(m.phase, .sending)
        // The cancelled send's answer arrives first; it must not move the phase.
        await sender.answer(0, .failed)
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(m.phase, .sending)
        await sender.answer(1, .sent)
        try await waitUntil { m.phase == .sent }
        XCTAssertEqual(m.phase, .sent)
    }

    /// Polls a condition for up to 10 s: long enough for any runner, and it returns as soon as it holds.
    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<1000 { if await condition() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
        XCTFail("timed out")
    }

    /// M8: Cancel during a send stops it and gives the form back, untouched.
    func testCancelWhileSendingReturnsToTheForm() async throws {
        let m = await model(GatedSender([.sent]))
        m.beginSend()
        for _ in 0..<50 where m.phase != .sending { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(m.phase, .sending)
        m.cancelSend()
        XCTAssertEqual(m.phase, .editing)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(m.phase, .editing, "the cancelled send's answer does not land")
        XCTAssertEqual(m.what, "x")
    }

    /// M10: the Worker's 254-character limit on the address.
    func testTheContactAddressIsAtMost254Characters() async {
        let m = await model(GatedSender([]))
        m.mayContact = true
        m.contact = String(repeating: "a", count: 242) + "@example.com"
        XCTAssertEqual(m.contact.utf16.count, 254)
        XCTAssertTrue(m.canSend)
        m.contact = "a" + m.contact
        XCTAssertFalse(m.canSend)
    }
}

/// Crash reports in Send Feedback (2026-11-11).
@MainActor
final class FeedbackCrashReportTests: XCTestCase {
    private actor RecordingSender: FeedbackSending {
        var sent: [FeedbackReport] = []
        let answer: FeedbackSendResult
        init(_ answer: FeedbackSendResult) { self.answer = answer }
        func send(_ report: FeedbackReport) async -> FeedbackSendResult { sent.append(report); return answer }
    }
    private static let facts = FeedbackModel.Facts(appVersion: "0.1.0", appBuild: "7", macOS: "Version 15.6",
                                                   accounts: 1, token: "3f2a9c1e-6b7d-4e8f-9a0b-1c2d3e4f5a6b")

    private func crashModel(_ sender: RecordingSender, ledger: CrashLedger) async -> FeedbackModel {
        let report = CrashReports.Report(fileName: "Farnsworth-2026-11-10-210000.ips", date: Date(),
                                         summary: "Exception: EXC_BAD_ACCESS (SIGSEGV)\n 0  Farnsworth  MailStore.write")
        let m = FeedbackModel(sender: sender, facts: { Self.facts }, readLog: { nil }, ledger: ledger,
                              readCrash: { sent in sent.contains(report.fileName) ? nil : report })
        await m.refreshFacts()
        m.findCrash()
        return m
    }

    /// A crash report that appears after the form was shown is never sent by Send: what goes is what the
    /// preview showed (security review, 2026-11-11).
    func testSendNeverPicksUpACrashThePreviewDidNotShow() async throws {
        let sender = RecordingSender(.sent)
        let appeared = CrashReports.Report(fileName: "Farnsworth-late.ips", date: Date(), summary: "late")
        let m = FeedbackModel(sender: sender, facts: { Self.facts }, readLog: { nil }, ledger: ledger(),
                              readCrash: { _ in appeared })
        await m.refreshFacts()   // shown before the report existed: no findCrash after it
        m.what = "Something."
        XCTAssertFalse(m.preview.contains("late"))
        await m.send()
        let sent = await sender.sent
        XCTAssertNil(sent.first?.logs, "Send attached a crash report the preview never showed")
    }

    private func ledger() -> CrashLedger {
        let name = "crash-ledger-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return CrashLedger(defaults: UserDefaults(suiteName: name)!)
    }

    /// A recent crash is included by default, shown in the preview, sent in the log field, and not offered
    /// again once sent.
    func testARecentCrashIsSentOnceAndShownFirst() async throws {
        let sender = RecordingSender(.sent)
        let book = ledger()
        let m = await crashModel(sender, ledger: book)
        XCTAssertNotNil(m.crash)
        XCTAssertTrue(m.includeCrash)
        m.what = "It quit."
        XCTAssertTrue(m.preview.contains("Crash report: Farnsworth-2026-11-10-210000.ips"))
        XCTAssertTrue(m.preview.contains("EXC_BAD_ACCESS"))
        await m.send()
        let sent = await sender.sent
        let logs = try XCTUnwrap(sent.first?.logs)
        XCTAssertTrue(logs.hasPrefix("=== Crash report Farnsworth-2026-11-10-210000.ips ==="), logs)
        XCTAssertEqual(book.sent, ["Farnsworth-2026-11-10-210000.ips"])
        XCTAssertNil(m.crash, "a sent crash report stayed on the form")
        let again = await crashModel(RecordingSender(.sent), ledger: book)
        XCTAssertNil(again.crash, "a sent crash report was offered again")
    }

    /// Unticked, it is not sent and not marked: it can still be sent later.
    func testAnUntickedCrashIsNeitherSentNorMarked() async {
        let sender = RecordingSender(.sent)
        let book = ledger()
        let m = await crashModel(sender, ledger: book)
        m.includeCrash = false
        m.what = "Something else."
        XCTAssertTrue(m.preview.contains("Crash report: not included"))
        await m.send()
        let sent = await sender.sent
        XCTAssertNil(sent.first?.logs)
        XCTAssertTrue(book.sent.isEmpty)
    }

    /// Review L8 (2026-11-11): the prompt attaches the crash it asked about, not an older one the form
    /// found when it was shown before that crash happened.
    func testThePromptAttachesTheNewestCrash() async {
        final class Box: @unchecked Sendable { var report: CrashReports.Report? }
        let box = Box()
        box.report = CrashReports.Report(fileName: "Farnsworth-old.ips", date: Date(), summary: "old")
        let m = FeedbackModel(sender: RecordingSender(.sent), facts: { Self.facts }, readLog: { nil },
                              ledger: ledger(), readCrash: { _ in box.report })
        await m.refreshFacts()
        m.findCrash()
        XCTAssertEqual(m.crash?.fileName, "Farnsworth-old.ips")
        box.report = CrashReports.Report(fileName: "Farnsworth-new.ips", date: Date(), summary: "new")
        await m.prepareForCrash()
        XCTAssertEqual(m.crash?.fileName, "Farnsworth-new.ips", "the prompt attached an older crash")
    }

    /// From the prompt after a crash: the form starts with the crash included and a first line written.
    func testThePromptStartsTheForm() async {
        let m = await crashModel(RecordingSender(.sent), ledger: ledger())
        m.includeCrash = false
        await m.prepareForCrash()
        XCTAssertTrue(m.includeCrash)
        XCTAssertEqual(m.what, "Farnsworth quit unexpectedly.")
        XCTAssertTrue(m.canSend)
    }
}

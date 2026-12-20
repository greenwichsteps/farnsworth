import Foundation
import Observation

/// Help > Send Feedback (GRE-580): the form, what it will send, and the send itself. One instance for the
/// app's life (held by the app, not the window), so closing the window keeps what was typed.
@MainActor
@Observable
public final class FeedbackModel {
    /// Attached to every report, and shown in the preview. Nothing about the user's mail.
    public struct Facts: Equatable, Sendable {
        public var appVersion: String
        public var appBuild: String
        public var macOS: String
        public var accounts: Int
        public var token: String
        public init(appVersion: String, appBuild: String, macOS: String, accounts: Int, token: String) {
            self.appVersion = appVersion; self.appBuild = appBuild; self.macOS = macOS
            self.accounts = accounts; self.token = token
        }

        /// This app's own facts. `accounts` is counted by the caller from the store.
        public static func current(accounts: Int, defaults: UserDefaults = .standard) -> Facts {
            let info = Bundle.main.infoDictionary ?? [:]
            return Facts(appVersion: info["CFBundleShortVersionString"] as? String ?? "unknown",
                         appBuild: info["CFBundleVersion"] as? String ?? "unknown",
                         macOS: ProcessInfo.processInfo.operatingSystemVersionString,
                         accounts: accounts, token: InstallToken.current(defaults))
        }
    }

    public enum Phase: Equatable { case editing, sending, sent, failed(FeedbackSendResult) }

    public enum LogState: Equatable { case off, reading, ready(String), unavailable }

    public struct Attached: Equatable {
        public var name: String
        public var shot: FeedbackReport.Screenshot
    }

    static let maxText = 5_000
    // The Worker's own shape (www/src/feedback.ts): narrower than RFC 5322 because the address lands in
    // a Linear description.
    private static let contactShape = /^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$/

    public var what = ""
    public var expected = ""
    public var mayContact = false
    public var contact = ""
    public private(set) var includeLogs = false
    public private(set) var logs: LogState = .off
    public private(set) var screenshot: Attached?
    public private(set) var screenshotError: String?
    public private(set) var phase: Phase = .editing
    public private(set) var facts: Facts?
    /// Farnsworth's newest crash report not yet sent, offered at the top of the log (2026-11-11).
    public private(set) var crash: CrashReports.Report?
    /// On by default when there is one: a crash is the report that most needs it.
    public var includeCrash = true
    /// The id of the report being written, made on the first Send and kept through a Try Again of the
    /// SAME report, so a resend is stored once (review M7). Any edit after that send makes a new id
    /// (re-review M2): an edited report is a different report, and the Worker would drop it as a resend.
    private var reportId: String?
    /// What `reportId` was made for: the report with an empty id.
    private var reportIdContent: FeedbackReport?
    private var sendTask: Task<Void, Never>?
    /// Bumped by every send and every Cancel: only the newest send may set the phase (re-review M1).
    private var sendGeneration = 0

    private let sender: any FeedbackSending
    private let loadFacts: @MainActor () async -> Facts
    private let readLog: @Sendable () async -> String?
    private let ledger: CrashLedger
    private let readCrash: @Sendable (Set<String>) -> CrashReports.Report?

    public init(sender: any FeedbackSending, facts: @escaping @MainActor () async -> Facts,
                readLog: @escaping @Sendable () async -> String?,
                ledger: CrashLedger = CrashLedger(),
                readCrash: @escaping @Sendable (Set<String>) -> CrashReports.Report? = { _ in nil }) {
        self.sender = sender
        self.loadFacts = facts
        self.readLog = readLog
        self.ledger = ledger
        self.readCrash = readCrash
    }

    /// The live app's: the endpoint, this process's log from the last hour.
    public convenience init(accounts: @escaping @MainActor () async -> Int) {
        self.init(sender: HTTPFeedbackSender(),
                  facts: { Facts.current(accounts: await accounts()) },
                  readLog: { FeedbackLog.collect(since: Date().addingTimeInterval(-3_600)) },
                  ledger: CrashLedger(),
                  readCrash: { CrashReports.newest(excluding: $0) })
    }

    /// Read when the window appears and again before sending: the account count can change.
    public func refreshFacts() async { facts = await loadFacts() }

    /// Looks for a crash report to offer. Only when the form is SHOWN (window appear, the prompt after a
    /// crash), never inside Send: a report found between the preview and Send would be sent unseen
    /// (security review, 2026-11-11).
    public func findCrash() {
        if crash == nil { crash = readCrash(ledger.sent) }
    }

    /// The prompt after a crash's Send Report: the crash included, and the form started for the tester.
    public func prepareForCrash() async {
        await refreshFacts()
        // Read again, never kept: an older crash found when the form was shown earlier would
        // otherwise be attached in place of the one the prompt asked about (review L8, 2026-11-11).
        crash = readCrash(ledger.sent)
        includeCrash = true
        if what.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { what = "Farnsworth quit unexpectedly." }
    }

    public func setIncludeLogs(_ on: Bool) async {
        includeLogs = on
        guard on else { logs = .off; return }
        logs = .reading
        let text = await readLog()
        guard includeLogs else { return }
        logs = text.map { .ready($0) } ?? .unavailable
    }

    public func attach(data: Data, name: String) {
        switch FeedbackScreenshot.prepare(data) {
        case .success(let shot):
            screenshot = Attached(name: name, shot: shot)
            screenshotError = nil
        case .failure(.notAnImage):
            screenshotError = "That file is not a PNG or JPEG picture."
        case .failure(.tooLarge):
            screenshotError = "That picture is too large. Choose a smaller one."
        }
    }

    public func attachFile(_ url: URL) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        // A screenshot is a few MB at most; refuse before reading something absurd into memory.
        guard size <= 50_000_000, let data = try? Data(contentsOf: url) else {
            screenshotError = "That picture is too large. Choose a smaller one."
            return
        }
        attach(data: data, name: url.lastPathComponent)
    }

    public func removeScreenshot() { screenshot = nil; screenshotError = nil }

    private var trimmedContact: String { contact.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The crash summary first (at most about 8 KB), then the log (capped at 32 KB by `FeedbackLog`):
    /// together under the Worker's 64 KB for this field.
    private var logText: String? {
        var parts: [String] = []
        if includeCrash, let crash { parts.append("=== Crash report \(crash.fileName) ===\n\(crash.summary)") }
        if includeLogs, case .ready(let text) = logs, !text.isEmpty { parts.append(text) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// Either answer is over the Worker's limit; the window says so, since Send alone would just grey out.
    public var tooLong: Bool { what.utf16.count > Self.maxText || expected.utf16.count > Self.maxText }

    public var canSend: Bool {
        guard facts != nil, phase != .sending else { return false }
        guard !what.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              // UTF-16 units, as the Worker's JavaScript `length` counts them: an emoji is two.
              what.utf16.count <= Self.maxText, expected.utf16.count <= Self.maxText else { return false }
        if mayContact, trimmedContact.utf16.count > 254 || trimmedContact.wholeMatch(of: Self.contactShape) == nil {
            return false
        }
        if includeLogs, logs == .reading { return false }
        return true
    }

    /// The report as it would go now, or nil while it cannot.
    public func report() -> FeedbackReport? {
        guard canSend, let facts else { return nil }
        let content = FeedbackReport(reportId: "", token: facts.token, what: what, expected: expected,
                                     contact: mayContact ? trimmedContact : nil, appVersion: facts.appVersion,
                                     appBuild: facts.appBuild, macOS: facts.macOS, accounts: facts.accounts,
                                     logs: logText, screenshot: screenshot?.shot)
        if reportId == nil || content != reportIdContent {
            reportId = UUID().uuidString.lowercased()
            reportIdContent = content
        }
        var report = content
        report.reportId = reportId!
        return report
    }

    /// Every value that will be sent, as the user reads it.
    public var preview: String {
        let f = facts
        var lines = [
            "What happened:", what.isEmpty ? "(blank)" : what, "",
            "What you expected:", expected.isEmpty ? "(blank)" : expected, "",
            "App: \(f?.appVersion ?? "...") (\(f?.appBuild ?? "..."))",
            "macOS: \(f?.macOS ?? "...")",
            "Accounts: \(f.map { String($0.accounts) } ?? "...")",
            "Install: \(f?.token ?? "...")",
            mayContact ? "Contact: \(trimmedContact)" : "Contact: not allowed",
        ]
        if let crash, includeCrash {
            lines.append("Crash report: \(crash.fileName)")
            lines.append(crash.summary)
        } else {
            lines.append(crash == nil ? "Crash report: none" : "Crash report: not included")
        }
        if let s = screenshot {
            let size = ByteCountFormatter.string(fromByteCount: Int64(s.shot.data.count), countStyle: .file)
            lines.append("Screenshot: \(s.name), \(size)")
        } else {
            lines.append("Screenshot: none")
        }
        switch (includeLogs, logs) {
        case (true, .ready(let text)) where !text.isEmpty:
            lines.append("Log:")
            lines.append(text)
        case (true, .reading): lines.append("Log: reading...")
        case (true, .ready): lines.append("Log: no lines from the last hour")
        case (true, .unavailable): lines.append("Log: could not be read, so none is sent")
        default: lines.append("Log: not included")
        }
        return lines.joined(separator: "\n")
    }

    public var failureMessage: String? {
        guard case .failed(let result) = phase else { return nil }
        switch result {
        case .offline: return "You're offline. Your report is still here; send it when you're connected."
        case .rateLimited: return "Too many reports just now. Try again later."
        case .unconfirmed:
            return "Couldn't confirm the report was received. It may have arrived. Trying again without changes won't send it twice."
        case .failed, .sent: return "Your report could not be sent. Try again in a moment."
        }
    }

    /// The window's Send: a task Cancel can stop (review M8).
    public func beginSend() {
        guard phase != .sending else { return }
        sendTask = Task { await self.send() }
    }

    /// Cancel while sending: the request is cancelled and the form comes back as it was. The report may
    /// still have arrived; its id makes a later Send store it once.
    public func cancelSend() {
        sendGeneration += 1
        sendTask?.cancel()
        sendTask = nil
        if phase == .sending { phase = .editing }
    }

    public func send() async {
        await refreshFacts()
        guard let report = report() else { return }
        sendGeneration += 1
        let generation = sendGeneration
        phase = .sending
        let result = await sender.send(report)
        // A cancelled or superseded send says nothing: Cancel already gave the form back, and a newer
        // send owns the phase now.
        guard generation == sendGeneration, !Task.isCancelled else { return }
        sendTask = nil
        if result == .sent {
            // Sent once: not offered again, by this form or by the prompt after a crash.
            if includeCrash, let crash { ledger.markSent(crash.fileName); self.crash = nil }
            clear()
            phase = .sent
        } else {
            phase = .failed(result)
        }
    }

    public func startAnother() { phase = .editing }

    /// Cancel: the form empties and the window closes.
    public func discard() {
        clear()
        phase = .editing
    }

    private func clear() {
        reportId = nil
        reportIdContent = nil
        what = ""; expected = ""; mayContact = false; contact = ""
        includeLogs = false; logs = .off; screenshot = nil; screenshotError = nil
        includeCrash = true
    }
}

/// The crash reports already sent or offered, by file name, so neither the form nor the prompt after a
/// crash offers one twice. In UserDefaults: a convenience on this Mac, not state about mail.
public struct CrashLedger: @unchecked Sendable {
    private let defaults: UserDefaults
    static let sentKey = "feedback.crashReportsSent"
    static let offeredKey = "feedback.crashReportsOffered"
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public var sent: Set<String> { Set(defaults.stringArray(forKey: Self.sentKey) ?? []) }
    public var offered: Set<String> { Set(defaults.stringArray(forKey: Self.offeredKey) ?? []) }
    public func markSent(_ name: String) { add(name, Self.sentKey) }
    public func markOffered(_ name: String) { add(name, Self.offeredKey) }
    private func add(_ name: String, _ key: String) {
        // The newest few only: reports past 14 days are not offered anyway.
        defaults.set(Array(([name] + (defaults.stringArray(forKey: key) ?? [])).prefix(50)), forKey: key)
    }
}

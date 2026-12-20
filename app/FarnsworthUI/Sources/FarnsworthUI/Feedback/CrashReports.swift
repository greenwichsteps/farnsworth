import Foundation

/// Farnsworth's own crash reports, for Help > Send Feedback and the prompt after a crash (2026-11-10:
/// a crash took the log with it, and macOS's own report goes to Apple, not to us).
///
/// macOS writes them to ~/Library/Logs/DiagnosticReports as `.ips`: a JSON header line, then a JSON
/// body. What is sent is a SUMMARY: the exception, the reason the process ended and the crashed thread's
/// stack. A crash report holds no mail; macOS already masks the user's folder in paths (`/Users/USER`).
public enum CrashReports {
    public struct Report: Equatable, Sendable {
        /// The file's name, which is how a report is remembered as sent or offered.
        public let fileName: String
        public let date: Date
        /// What is sent, and shown in the preview first.
        public let summary: String
    }

    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
    }

    /// Reports older than this are not offered: a tester two weeks on has moved past it.
    public static let recent: TimeInterval = 14 * 24 * 3_600
    /// The most frames of the crashed thread sent; the cause is near the top.
    static let maxFrames = 40

    /// The newest Farnsworth crash report in `directory` written after `since`, skipping `exclude` (sent or
    /// already offered). Only files named for this app: another process's report is never read.
    public static func newest(in directory: URL = CrashReports.directory, appName: String = "Farnsworth",
                              since: Date = Date().addingTimeInterval(-CrashReports.recent),
                              excluding exclude: Set<String> = []) -> Report? {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
        else { return nil }
        let candidates = files.filter {
            let name = $0.lastPathComponent
            return name.hasPrefix(appName + "-") && name.hasSuffix(".ips") && !exclude.contains(name)
        }
        .compactMap { url -> (URL, Date)? in
            guard let date = (try? url.resourceValues(forKeys: Set(keys)))?.contentModificationDate, date >= since
            else { return nil }
            return (url, date)
        }
        .sorted { $0.1 > $1.1 }
        for (url, date) in candidates {
            guard let data = try? Data(contentsOf: url), let summary = summarize(data) else { continue }
            return Report(fileName: url.lastPathComponent, date: date, summary: summary)
        }
        return nil
    }

    /// The summary of one `.ips` file, or nil if it is not one macOS wrote in the shape read here.
    static func summarize(_ data: Data) -> String? {
        guard let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any],
              let body = try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...]) as? [String: Any]
        else { return nil }
        var lines: [String] = []
        let version = [header["app_version"], header["build_version"]].compactMap { $0 as? String }.filter { !$0.isEmpty }
        lines.append("Crash: \(header["name"] as? String ?? "?") \(version.joined(separator: " ("))\(version.count > 1 ? ")" : "")")
        if let when = header["timestamp"] as? String { lines.append("When: \(when)") }
        if let os = header["os_version"] as? String { lines.append("macOS: \(os)") }
        if let e = body["exception"] as? [String: Any] {
            lines.append("Exception: \(e["type"] as? String ?? "?") (\(e["signal"] as? String ?? "?"))")
        }
        if let t = body["termination"] as? [String: Any], let why = t["indicator"] as? String {
            lines.append("Termination: \(why)")
        }
        if let asi = body["asi"] as? [String: [String]] {
            for (image, notes) in asi.sorted(by: { $0.key < $1.key }) {
                lines.append("Note (\(image)): \(notes.joined(separator: " | "))")
            }
        }
        let images = (body["usedImages"] as? [[String: Any]]) ?? []
        if let threads = body["threads"] as? [[String: Any]], let index = body["faultingThread"] as? Int,
           threads.indices.contains(index) {
            let thread = threads[index]
            lines.append("Crashed thread \(index)\((thread["queue"] as? String).map { " (\($0))" } ?? ""):")
            for (n, frame) in ((thread["frames"] as? [[String: Any]]) ?? []).prefix(maxFrames).enumerated() {
                let imageIndex = frame["imageIndex"] as? Int ?? -1
                let image = images.indices.contains(imageIndex) ? (images[imageIndex]["name"] as? String ?? "?") : "?"
                var where_ = frame["symbol"] as? String ?? "offset \(frame["imageOffset"] as? Int ?? 0)"
                if let file = frame["sourceFile"] as? String, let line = frame["sourceLine"] as? Int {
                    where_ += "  \(file):\(line)"
                }
                lines.append(String(format: "%2d  ", n) + "\(image)  \(where_)")
            }
        }
        // Through the log's own scrubber, as everything else Feedback sends (privacy review L1,
        // 2026-11-11): an exception or note could one day quote something private.
        return lines.map(FeedbackLog.scrubbed).joined(separator: "\n")
    }
}

/// The launch prompt after a crash (2026-11-11): offer each crash report once, never one already sent.
public enum CrashPrompt {
    public static let title = "Farnsworth quit unexpectedly."
    public static let message = "Send its crash report to help fix it? You'll see everything before it's sent. It holds none of your mail."

    /// The report to ask about at this launch, recorded as offered so the next launch does not ask again.
    public static func next(ledger: CrashLedger = CrashLedger(),
                            find: (Set<String>) -> CrashReports.Report? = { CrashReports.newest(excluding: $0) })
        -> CrashReports.Report? {
        guard let report = find(ledger.sent.union(ledger.offered)) else { return nil }
        ledger.markOffered(report.fileName)
        return report
    }
}

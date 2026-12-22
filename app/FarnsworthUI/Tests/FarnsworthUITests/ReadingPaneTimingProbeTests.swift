import XCTest
import AppKit
import WebKit
import MailStore
@testable import FarnsworthUI

/// Times every stage of opening a conversation against a COPY of a real store (GRE-515). A measurement
/// tool, not a regression test: skipped unless pointed at a store.
///
///     sqlite3 ~/Library/Application\ Support/Farnsworth/mail.sqlite ".backup '/tmp/x/mail.sqlite'"
///     FARNSWORTH_TIMING_STORE=/tmp/x/mail.sqlite swift test --package-path app/FarnsworthUI \
///         --filter ReadingPaneTimingProbe
///
/// Add `-c release -Xswiftc -enable-testing` for the optimized numbers. Never point it at the live
/// store: `MailStore.onDisk` runs migrations.
@MainActor
final class ReadingPaneTimingProbeTests: XCTestCase {
    private func ms(_ start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    private struct Stats {
        var samples: [String: [Double]] = [:]
        mutating func add(_ key: String, _ v: Double) { samples[key, default: []].append(v) }
        func report() -> String {
            samples.keys.sorted().map { key in
                let v = samples[key]!.sorted()
                let median = v[v.count / 2], p90 = v[min(v.count - 1, v.count * 9 / 10)]
                // Two rows are sizes, not times.
                let unit = key.hasSuffix("KB") || key.hasSuffix("per thread") ? "" : " ms"
                return String(format: "%-34@ n=%3d  median %8.2f%@  p90 %8.2f%@  max %8.2f%@",
                              key as NSString, v.count, median, unit, p90, unit, v.last!, unit)
            }.joined(separator: "\n")
        }
    }

    func testTimeEachStageOfOpeningAConversation() async throws {
        guard let path = ProcessInfo.processInfo.environment["FARNSWORTH_TIMING_STORE"] else {
            throw XCTSkip("set FARNSWORTH_TIMING_STORE to a COPY of a real mail.sqlite")
        }
        let store = try MailStore.onDisk(at: URL(fileURLWithPath: path), queue: .ephemeral())
        let accounts = Set(try await store.accounts().map(\.id))
        let threads = try await store.threadSummaries(inLabel: "INBOX", accounts: accounts, limit: 30)
        XCTAssertFalse(threads.isEmpty)
        var stats = Stats()
        var missingBodies = 0
        var htmlForWeb: [(String, ImagePolicy)] = []

        for t in threads {
            let account = t.accountId
            // 1. The coordinator's fetchMissingBodies, local half (no network in this probe).
            var start = ContinuousClock.now
            let ids = try await store.messages(inThread: t.id, accountId: account).map(\.id)
            for id in ids {
                let b = try await store.body(messageID: id, accountId: account)
                if b == nil || b?.needsInlineImageFetch == true { missingBodies += 1 }
            }
            stats.add("1 coordinator body check", ms(start))

            // 2. The whole ReadingPaneModel.load, as the app runs it.
            let model = ReadingPaneModel(store: store)
            start = ContinuousClock.now
            await model.load(.thread(account: account, id: t.id), accounts: accounts)
            stats.add("2 ReadingPaneModel.load TOTAL", ms(start))
            stats.add("2 messages per thread", Double(model.messages.count))

            // 3. Its pieces, one by one.
            start = ContinuousClock.now
            let msgs = try await store.messages(inThread: t.id, accountId: account)
            stats.add("3a messages(inThread:)", ms(start))
            start = ContinuousClock.now
            for label in ["UNREAD", "STARRED", "SENT", "SPAM", "DRAFT", "TRASH"] {
                _ = try await store.messageIDs(inThread: t.id, accountId: account, withLabel: label)
            }
            stats.add("3b six messageIDs(withLabel:)", ms(start))
            start = ContinuousClock.now
            _ = try await store.trustedSenders()
            stats.add("3c trustedSenders", ms(start))
            start = ContinuousClock.now
            _ = try await store.labelIDs(inThread: t.id, accountId: account)
            _ = try await store.allLabels(accounts: [account])
            stats.add("3d chips (labelIDs + allLabels)", ms(start))
            for m in msgs {
                start = ContinuousClock.now
                let body = try await store.body(messageID: m.id, accountId: account)
                stats.add("3e body(messageID:) each", ms(start))
                start = ContinuousClock.now
                _ = try await store.attachments(forMessage: m.id, accountId: account)
                stats.add("3f attachments each", ms(start))
                if let raw = body?.html, !raw.isEmpty {
                    stats.add("3g html body KB", Double(raw.utf8.count) / 1024)
                    start = ContinuousClock.now
                    let images = try await store.inlineImages(forMessage: m.id, accountId: account)
                    let rendered = await ReadingPaneModel.renderedHTML(raw, images: images, mark: "fwprobe")
                    stats.add("3h renderedHTML each", ms(start))
                    // 4. What EmailWebView's Coordinator.load runs on the MAIN actor before loading.
                    start = ContinuousClock.now
                    _ = EmailSanitizer.document(fromEmailHTML: rendered.html,
                                                imagePolicy: .embeddedOnly)
                    stats.add("4 EmailSanitizer.document each", ms(start))
                    htmlForWeb.append((rendered.html, .embeddedOnly))
                }
            }
        }

        // 5. A real web view, configured like EmailWebView.makeNSView, until didFinish. The first is
        // the cold one (WebContent process launch); the rest are what a warm app pays.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        for (i, (html, policy)) in htmlForWeb.prefix(20).enumerated() {
            let start = ContinuousClock.now
            let config = WKWebViewConfiguration()
            config.defaultWebpagePreferences.allowsContentJavaScript = false
            config.websiteDataStore = EmailWebStore.shared
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 700, height: 240), configuration: config)
            window.contentView = web
            let made = ms(start)
            let waiter = FinishWaiter()
            web.navigationDelegate = waiter
            let doc = EmailSanitizer.document(fromEmailHTML: html, imagePolicy: policy)
            web.loadHTMLString(doc, baseURL: nil)
            await waiter.finished()
            stats.add(i == 0 ? "5 web view COLD make" : "5 web view warm make", made)
            stats.add(i == 0 ? "5 web view COLD to didFinish" : "5 web view warm to didFinish", ms(start))
        }

        print("GRE-515 TIMING (\(threads.count) inbox threads, \(missingBodies) bodies not cached)\n"
              + stats.report())
    }
}

@MainActor
private final class FinishWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var done = false
    func finished() async {
        if done { return }
        await withCheckedContinuation { continuation = $0 }
    }
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            done = true
            continuation?.resume()
            continuation = nil
        }
    }
}

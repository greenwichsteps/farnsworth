import XCTest
import MailStore
@testable import FarnsworthUI

/// Times `ReadingPaneModel.refreshMessages()` with a conversation open (perf audit 2026-10-14, P2). A
/// measurement tool, not a regression test: skipped unless `FARNSWORTH_PERF=1`.
///
///     FARNSWORTH_PERF=1 swift test --package-path app/FarnsworthUI -c release -Xswiftc -enable-testing \
///         --filter PaneRefreshCostProbe
///
/// `refreshMessages` runs on every sync tick (15 s focused) and after every compose autosave while a
/// conversation is open. Two cases, each on two synthetic threads in an in-memory store:
/// - **no change**: the conversation is exactly as loaded, the every-tick case;
/// - **one arrival**: one new message lands per call, the autosave case (Gmail gives every saved draft a
///   new message id, so each autosave in an open thread is an arrival).
///
/// Threads: 20 messages of ~100 KB HTML with two inline PNGs each (audit A6), and 40 messages of
/// ~35 KB HTML with no images (audit A2).
@MainActor
final class PaneRefreshCostProbeTests: XCTestCase {
    private func ms(_ start: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    private func html(kb: Int, cids: [String]) -> String {
        let images = cids.map { "<img src=\"cid:\($0)\" width=10 height=10>" }.joined()
        let para = "<p>Lorem ipsum dolor sit amet, <a href=\"https://example.com/x\">consectetur</a> adipiscing elit, sed do eiusmod tempor.</p>\n"
        let body = String(repeating: para, count: max(1, kb * 1024 / para.utf8.count))
        return "<html><body>\(images)\(body)<div class=\"gmail_quote\">quoted</div></body></html>"
    }

    /// A thread of `count` messages, each with an HTML body of `kb` KB and `images` inline PNGs on disk.
    private func makeStore(count: Int, kb: Int, images: Int, dir: URL) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "UNREAD", name: "Unread", type: "system"),
                                  Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        let png = Data(repeating: 0xAB, count: 50 * 1024)
        for i in 0..<count {
            let id = "m\(i)"
            try await s.upsertMessages([Message(id: id, threadId: "T", sender: "S \(i) <s\(i)@x.com>",
                                                toRecipients: "me@x.com, b@x.com", subject: "Subject",
                                                snippet: "snippet &amp; more",
                                                internalDate: Date(timeIntervalSince1970: Double(i)))])
            let cids = (0..<images).map { "img\(i)-\($0)@x" }
            try await s.setBody(MessageBody(messageId: id, html: html(kb: kb, cids: cids), plain: nil),
                                messageID: id)
            for cid in cids {
                let file = dir.appendingPathComponent("\(cid).png")
                try png.write(to: file)
                try await s.upsertInlineImage(InlineImage(messageId: id, contentId: cid, mimeType: "image/png",
                                                          filePath: file.path))
            }
        }
        return s
    }

    private func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }

    func testTimeRefreshMessages() async throws {
        guard ProcessInfo.processInfo.environment["FARNSWORTH_PERF"] == "1" else {
            throw XCTSkip("set FARNSWORTH_PERF=1 to time refreshMessages")
        }
        var lines: [String] = []
        for (count, kb, images) in [(20, 100, 2), (40, 35, 0)] {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("pane-refresh-probe-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let s = try await makeStore(count: count, kb: kb, images: images, dir: dir)
            let model = ReadingPaneModel(store: s)
            await model.load(.thread("T"), accounts: [Account.migratedID])
            XCTAssertEqual(model.messages.count, count)

            // Warm-up, then the every-tick case.
            await model.refreshMessages()
            var noChange: [Double] = []
            for _ in 0..<20 {
                let start = ContinuousClock.now
                await model.refreshMessages()
                noChange.append(ms(start))
            }
            XCTAssertEqual(model.messages.count, count, "nothing arrived")

            // The autosave case: one new message (a draft's new id) per call.
            var arrival: [Double] = []
            for j in 0..<10 {
                let id = "new\(j)"
                try await s.upsertMessages([Message(id: id, threadId: "T", sender: nil, toRecipients: "a@x.com",
                                                    subject: "Subject",
                                                    internalDate: Date(timeIntervalSince1970: 1_000_000 + Double(j)))])
                let start = ContinuousClock.now
                await model.refreshMessages()
                arrival.append(ms(start))
            }
            XCTAssertEqual(model.messages.count, count + 10, "every arrival reached the pane")

            let label = "\(count) msgs x \(kb) KB, \(images) img"
            lines.append(String(format: "%@  no change: median %7.2f ms (min %7.2f max %7.2f)",
                                label as NSString, median(noChange), noChange.min()!, noChange.max()!))
            lines.append(String(format: "%@  one arrival: median %7.2f ms (min %7.2f max %7.2f)",
                                label as NSString, median(arrival), arrival.min()!, arrival.max()!))
        }
        print("PANE-REFRESH-PROBE\n" + lines.joined(separator: "\n"))
    }
}

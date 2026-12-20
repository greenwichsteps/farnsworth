import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI

/// GRE-580: the Send Feedback window draws inside its minimum width in every state, light and dark (the
/// `RowOverflowTests` lesson: in a real window, ink beyond the frame means it overflowed).
@MainActor
final class FeedbackViewTests: XCTestCase {
    private struct Sender: FeedbackSending {
        let answer: FeedbackSendResult
        func send(_ report: FeedbackReport) async -> FeedbackSendResult { answer }
    }

    private func model(_ answer: FeedbackSendResult = .sent) async -> FeedbackModel {
        let m = FeedbackModel(sender: Sender(answer: answer), facts: {
            .init(appVersion: "0.1.0", appBuild: "7", macOS: "Version 15.6 (Build 24G84)", accounts: 2,
                  token: "3f2a9c1e-6b7d-4e8f-9a0b-1c2d3e4f5a6b")
        }, readLog: { (0..<40).map { "09:00:\($0).000 sync: a long line of public text that goes on and on \($0)" }.joined(separator: "\n") })
        await m.refreshFacts()
        return m
    }

    private func inkBeyond(_ model: FeedbackModel, dark: Bool, name: String) throws -> Int {
        let width = FeedbackView.minWidth, slack: CGFloat = 200
        let view = HStack(spacing: 0) {
            FeedbackView(model: model, close: {}).frame(width: width)
            Spacer(minLength: 0)
        }
        .frame(width: width + slack, alignment: .leading)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width + slack, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: width + slack, height: max(host.fittingSize.height, 1))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"],
           let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: out).appendingPathComponent("feedback-\(name)-\(dark ? "dark" : "light").png"))
        }
        XCTAssertGreaterThan(host.fittingSize.height, 60, "\(name) did not lay out")
        let from = Int((width + 2) * CGFloat(rep.pixelsWide) / host.bounds.width)
        var ink = 0
        for y in 0 ..< rep.pixelsHigh {
            for x in from ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { ink += 1 }
        }
        return ink
    }

    func testEveryStateFitsItsMinimumWidthLightAndDark() async throws {
        let empty = await model()

        let filled = await model()
        filled.what = String(repeating: "The list jumped when I archived the last conversation. ", count: 6)
        filled.expected = "The next conversation selected."
        filled.mayContact = true
        filled.contact = "a.rather.long.address.for.a.tester@example-company-domain.com"
        await filled.setIncludeLogs(true)
        filled.attach(data: FeedbackModelTests.jpeg,
                      name: "Screenshot 2026-11-06 at 21.04.33 with a very long file name.jpg")

        let failed = await model(.offline)
        failed.what = "x"
        await failed.send()
        XCTAssertNotNil(failed.failureMessage)

        let sent = await model(.sent)
        sent.what = "x"
        await sent.send()
        XCTAssertEqual(sent.phase, .sent)

        for (name, m) in [("empty", empty), ("filled", filled), ("failed", failed), ("sent", sent)] {
            for dark in [false, true] {
                XCTAssertEqual(try inkBeyond(m, dark: dark, name: name), 0, "\(name) \(dark ? "dark" : "light")")
            }
        }
    }

    func testTheWindowID() {
        XCTAssertEqual(FeedbackView.windowID, "send-feedback")
    }
}

@MainActor
final class SendFeedbackMenuItemTests: XCTestCase {
    func testTheHelpMenuItemIsNamedAsTheIssueSays() {
        XCTAssertEqual(SendFeedbackMenuItem.title, "Send Feedback…")
    }
}

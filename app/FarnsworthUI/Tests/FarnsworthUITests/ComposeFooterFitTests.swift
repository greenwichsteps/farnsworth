import XCTest
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// The compose footer on a REPLY (Save Draft, Cancel, Send & Archive, Send) fits the window at its
/// 520 pt minimum: "Send & Archive" became words rather than an icon (founder, 2026-11-02).
@MainActor
final class ComposeFooterFitTests: XCTestCase {
    func testAReplysFooterFitsTheNarrowestWindow() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
            toRecipients: "me@self.com", subject: "Hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "original"), messageID: "m1")
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: s, composing: NoComposing())
        XCTAssertTrue(model.canSendAndArchive, "the fixture must show the button it measures")

        let width: CGFloat = 520, slack: CGFloat = 300
        let framed = HStack(spacing: 0) {
            ComposeWindow(model: model).environment(\.palette, .light).frame(width: width, height: 600)
            Spacer(minLength: 0)
        }
        .frame(width: width + slack, height: 600, alignment: .leading)
        let host = NSHostingView(rootView: framed)
        host.frame = NSRect(x: 0, y: 0, width: width + slack, height: 600)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let from = Int((width + 2) * CGFloat(rep.pixelsWide) / host.bounds.width)
        var ink = 0
        for y in 0 ..< rep.pixelsHigh {
            for x in from ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { ink += 1 }
        }
        XCTAssertEqual(ink, 0, "the reply compose window draws past its 520 pt minimum width")
        if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
            let crop = rep.cgImage.flatMap { $0.cropping(to: CGRect(x: 0, y: 0, width: from, height: rep.pixelsHigh)) }
            if let crop { try NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("compose-reply-520.png")) }
        }
    }
}

import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// Renders the top of the reading pane for a spam message, so its vertical spacing can be looked at
/// against another Mac mail app's rather than argued about (founder, 2026-09-28: "we are wasting a lot of
/// vertical space ... towards the top of the reading pane"). A plain-text body, because a headless
/// render never loads a web view, and the question is everything above the body anyway.
///
///     FARNSWORTH_PREVIEW=1 swift test --package-path app/FarnsworthUI --filter ReadingPaneTopPreview
@MainActor
final class ReadingPaneTopPreviewTests: XCTestCase {
    actor NoFlush: MutationFlushing { func flush() async -> FlushOutcome { FlushOutcome() } }

    func testWriteTheReadingPaneTop() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FARNSWORTH_PREVIEW"] == "1",
                          "set FARNSWORTH_PREVIEW=1 to write the render")
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "SPAM", name: "SPAM", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "Priya <priya@hiringnow.example>",
                                            toRecipients: "lee@greystoneco.example", subject: "Designer / Developer",
                                            snippet: "Hi, Sorry for disturbing you",
                                            internalDate: Date(timeIntervalSince1970: 1_790_000_000))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil,
                                        plain: "Hi,\n\nSorry for disturbing you,\n\nDo you want to develop a new website?"),
                            messageID: "m1")
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "SPAM")])
        let c = MailboxCoordinator(store: s, flush: NoFlush())
        await c.start()
        await c.select(item: .systemLabel(id: "SPAM", name: "Spam"))
        await c.select(.thread("t1"))
        XCTAssertEqual(c.reading.messages.count, 1)

        let view = ConversationView(model: c.reading, coordinator: c)
            .environment(\.palette, Palette.light)
            .background(Color.white)
        let (w, h): (CGFloat, CGFloat) = (560, 300)
        let host = NSHostingView(rootView: view.frame(width: w, height: h, alignment: .top))
        host.frame = NSRect(x: 0, y: 0, width: w, height: h)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        pump(0.3)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FARNSWORTH_PREVIEW_OUT"]
                      ?? NSTemporaryDirectory() + "reading-pane-top.png")
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: out)
        print("wrote \(out.path)")
    }

    private func pump(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }
}

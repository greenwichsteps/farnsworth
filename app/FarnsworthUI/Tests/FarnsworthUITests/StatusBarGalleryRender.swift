import XCTest
import SwiftUI
@testable import FarnsworthUI

/// Every line the bottom-left status bar can show, drawn as the app draws it at the sidebar's usual
/// width, in one picture per appearance (founder, 2026-11-04: "show me what all the little popups
/// look like"). A picture, not a check: it runs only when `FW_RENDER_DIR` asks for one.
@MainActor
final class StatusBarGalleryRender: XCTestCase {
    private struct Item { let line: String; var button: StatusAction? = nil }

    private static let signIn = { (line: String) in StatusAction(title: line, message: line, isLine: true) {} }
    private static let sent = StatusAction(title: "Undo Send", message: "Message sent.", prominent: true) {}
    private static let sentTwo = StatusAction(title: "Undo Send", message: "2 messages sent.", prominent: true,
                                              choices: [.init(title: "To b@y.com: Second") {},
                                                        .init(title: "To a@x.com: First") {}]) {}

    private let sections: [(String, [Item])] = [
        ("Triage", [
            Item(line: "Archived"), Item(line: "Archived 3 conversations"),
            Item(line: "Marked read"), Item(line: "Marked 4 messages unread"),
            Item(line: "Starred"), Item(line: "Unstarred 2 conversations"), Item(line: "Starred message"),
            Item(line: "Marked as important"), Item(line: "Marked as not important"),
            Item(line: "Moved to Inbox"), Item(line: "Reported as spam"),
            Item(line: "Moved to Trash"), Item(line: "Moved 5 conversations to Trash"),
            Item(line: "Restored from Trash"), Item(line: "Moved to Receipts"),
            Item(line: "Moved to Promotions"), Item(line: "Undid move to trash"),
        ]),
        ("Labels", [
            Item(line: "Labeled Travel"), Item(line: "Labeled Travel 3 conversations"), Item(line: "Removed Travel"),
            Item(line: "Label created"), Item(line: "Label created in 2 accounts"), Item(line: "Label applied"),
            Item(line: "Label renamed"), Item(line: "Label color changed"), Item(line: "Label updated"),
            Item(line: "Label deleted"),
            Item(line: "Label created, but couldn't apply it."), Item(line: "Couldn't apply that label."),
            Item(line: "Couldn't apply that label: it isn't identified by account."),
            Item(line: "Couldn't check which account this mail belongs to."),
            Item(line: "Travel is a label in lee@work.com. Mail from another account can't carry it."),
        ]),
        ("Send", [
            Item(line: "Message sent.", button: sent),
            Item(line: "Archived", button: sent),
            Item(line: "2 messages sent.", button: sentTwo),
            Item(line: "Send undone. The message is in Drafts."),
            Item(line: "Too late to undo. The message was sent."),
            Item(line: "Couldn't save your latest changes to this draft, so it was not sent. It is in Drafts."),
            Item(line: "Message not sent: The Internet connection appears to be offline. It is in Drafts."),
        ]),
        ("Accounts", [
            Item(line: "Sign in again to lee@greystoneco.example.", button: signIn("Sign in again to lee@greystoneco.example.")),
            Item(line: "2 accounts need you to sign in again.", button: signIn("2 accounts need you to sign in again.")),
            Item(line: "Finish signing in to lee@greystoneco.example in your browser.",
                 button: StatusAction(title: "Cancel", message: "Finish signing in to lee@greystoneco.example in your browser.") {}),
            Item(line: "Signed in to lee@greystoneco.example."),
            Item(line: "Could not sync lee@greystoneco.example."), Item(line: "Could not sync 3 accounts."),
            Item(line: "Farnsworth could not read its list of accounts."),
            Item(line: "This account is a@x.com, but you signed in as b@y.com. Farnsworth has not changed anything. Try again and choose a@x.com."),
        ]),
        ("Errors and reverts", [
            Item(line: "Couldn't save that change."), Item(line: "Couldn't save all of that. Press ⌘Z to undo the rest."),
            Item(line: "Couldn't archive. Undone."), Item(line: "Couldn't move to Trash. Undone."),
            Item(line: "Couldn't label Travel. Undone."), Item(line: "Couldn't save some changes. Undone."),
        ]),
    ]

    private func gallery(width: CGFloat, palette: Palette) -> some View {
        HStack(alignment: .top, spacing: 24) {
            ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                VStack(alignment: .leading, spacing: 10) {
                    Text(section.0).font(.system(size: 13, weight: .semibold)).foregroundStyle(palette.text.color)
                    ForEach(Array(section.1.enumerated()), id: \.offset) { _, item in
                        VStack(spacing: 0) {
                            Divider()
                            MailboxStatusBarContent(line: item.line, button: item.button,
                                                    leadingInset: MailboxColumns.sidebarContentLeading)
                        }
                        .background(.bar)
                        .frame(width: width)
                        .overlay(Rectangle().stroke(palette.textMuted.color.opacity(0.25), lineWidth: 0.5))
                    }
                }
            }
        }
        .padding(20)
        .background(palette.surface.color)
        .environment(\.palette, palette)
    }

    func testRenderEveryStatusLine() throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        for (name, palette, look) in [("light", Palette.light, NSAppearance.Name.aqua), ("dark", Palette.dark, .darkAqua)] {
            let host = NSHostingView(rootView: gallery(width: MailboxColumns.sidebarIdeal, palette: palette))
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("status-bar-gallery-\(name).png"))
        }
    }
}

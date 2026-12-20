import XCTest
import SwiftUI
@testable import FarnsworthUI
import MailStore

/// The open message's header and the conversation header at a narrow and a wide pane (founder,
/// 2026-12-05, beside another Mac mail app). A picture, not a check: it runs only when `FW_RENDER_DIR` asks.
@MainActor
final class NarrowHeaderRender: XCTestCase {
    func testRenderNarrowHeader() throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        let to = ["avery6868", "robinsharp", "casey118", "pat.quinn", "morgan.lee", "riley.hale617",
                  "jordan.ng", "taylor.kim2010"].map { Person(name: "\($0)@gmail.com", address: "\($0)@gmail.com") }
        let m = ReadingMessage(id: "m1", accountId: Account.migratedID, sender: "Dana Park",
                               senderAddress: "dana_park@gmail.com", senderAddressDisplay: "dana_park@gmail.com",
                               date: "Dec 5, 2026 at 11:16\u{202F}AM", dateCompact: "12/5/26",
                               snippet: "x", isUnread: false, isStarred: false, isSent: false,
                               isDraft: false, isInTrash: false, to: to, cc: [], bcc: [],
                               body: .plain(visible: "Hi all, see https://example.com", quoted: nil), attachments: [],
                               isInSpam: false, hasRemoteImages: false, imagePolicy: .embeddedOnly)
        let palette = Palette.dark
        let store = try MailStore()
        func pane(_ width: CGFloat) -> some View {
            VStack(alignment: .leading, spacing: 12) {
                ConversationHeader(subject: "Notes from the Thursday planning lunch (round two)",
                                   chips: [LabelChip(id: "INBOX", name: "Inbox", colorHex: nil)],
                                   allExpanded: true, showsExpandAll: true, onRemoveChip: { _ in }, onToggleAll: {})
                MessageView(message: m, store: store, onCollapse: {}, onToggleStar: {}, menu: .none,
                            onLoadImages: {}, onAlwaysLoadImages: {}, onNotSpam: {},
                            onNewMessageTo: { _ in }, onSearchFor: { _ in }, onAttachmentAlert: { _ in })
            }
            .frame(width: width)
            .background(Color.red.opacity(0.08))
        }
        let view = HStack(alignment: .top, spacing: 30) { pane(MailboxColumns.detailMin); pane(620) }
            .padding(20)
            .background(palette.surface.color)
            .environment(\.palette, palette)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: out).appendingPathComponent("narrow-header.png"))
    }
}

import XCTest
import SwiftUI
@testable import FarnsworthUI

/// The bars under an open message's header, in the Apple Mail style (founder, 2026-11-10), at a roomy and
/// the narrowest pane width, one picture per appearance. A picture, not a check: it runs only when
/// `FW_RENDER_DIR` asks for one.
@MainActor
final class NoticeBarGalleryRender: XCTestCase {
    private func gallery(palette: Palette) -> some View {
        HStack(alignment: .top, spacing: 32) {
            ForEach([CGFloat(640), MailboxColumns.detailMin], id: \.self) { width in
                VStack(alignment: .leading, spacing: 14) {
                    Text("\(Int(width)) pt pane").font(.system(size: 13, weight: .semibold)).foregroundStyle(palette.text.color)
                    self.item("Mailing list, with close", UnsubscribeBar(onClose: {}, onUnsubscribe: {}), width)
                    self.item("Mailing list, unsubscribed", UnsubscribeBar(done: true, onClose: {}, onUnsubscribe: {}), width)
                    self.item("Remote images", RemoteImagesBar(step: .blocked), width)
                    self.item("Remote images, sender not verified", RemoteImagesBar(step: .unconfirmed), width)
                    self.item("Spam", SpamBar(onNotSpam: {}), width)
                    self.item("Sign-in code and link", LoginCodeBar(
                        offer: LoginCode.Offer(code: "552019", link: URL(string: "https://slack.com/z/abc")),
                        onCopy: { _ in }, onOpen: { _ in }), width)
                    self.item("Remote images, after Load images", RemoteImagesBar(
                        step: .offerAlways(senderAddress: "newsletter@peekabook.example")), width)
                }
            }
        }
        .padding(20)
        .background(palette.surface.color)
        .environment(\.palette, palette)
    }

    private func item(_ title: String, _ bar: some View, _ width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11)).foregroundStyle(Palette.light.textMuted.color)
            bar.frame(width: width - 2 * Space.s4)
        }
    }

    func testRenderEveryBar() throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        for (name, palette, look) in [("light", Palette.light, NSAppearance.Name.aqua), ("dark", Palette.dark, .darkAqua)] {
            let host = NSHostingView(rootView: gallery(palette: palette))
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("notice-bars-\(name).png"))
        }
    }
}

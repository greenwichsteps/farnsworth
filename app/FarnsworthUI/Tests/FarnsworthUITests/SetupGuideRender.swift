import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// The three screens the site's setup guide (www/web/setup) walks through, drawn at 2x for the page
/// (founder, 2026-12-29): the welcome screen's choice, the client step of "Run it yourself", and
/// Settings > Accounts showing an account on its personal project. Rendered headlessly, so the mini's 1x
/// display does not matter. A picture, not a check: it runs only when `FW_RENDER_DIR` asks for one.
/// The site's copies are `www/web/shots/setup-*.webp` (recipe in `www/web/shots/README.md`).
@MainActor
final class SetupGuideRender: XCTestCase {
    private static let scale: CGFloat = 2
    /// Where the "Signs in through" group starts in the form, measured from a full render (points from the top).
    private static let signsInThroughTop: CGFloat = 660

    /// Draws `view` at `size` points into a bitmap `scale` times as dense, optionally cropped to `crop` (points).
    private func png<V: View>(_ view: V, size: CGSize, crop: CGRect? = nil, look: NSAppearance.Name,
                              to url: URL) throws {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: look)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))   // let models and tasks settle
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * Self.scale), pixelsHigh: Int(size.height * Self.scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        var image = try XCTUnwrap(rep.cgImage)
        if let crop {
            image = try XCTUnwrap(image.cropping(to: CGRect(x: crop.minX * Self.scale, y: crop.minY * Self.scale,
                                                            width: crop.width * Self.scale,
                                                            height: crop.height * Self.scale)))
        }
        let out = NSBitmapImageRep(cgImage: image)
        try XCTUnwrap(out.representation(using: .png, properties: [:])).write(to: url)
    }

    func testRenderTheSetupGuideScreens() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        let out = URL(fileURLWithPath: dir)
        let reader = OwnClientStepModelTests.FakeReader(hasBuiltInClient: true)

        // Settings > Accounts: the showcase's personal account, on its own project.
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "p", email: "nell.kirkham@example.com", sortIndex: 0))
        try await store.saveAccountSetup(id: "p", nickname: "Personal", categorizedInbox: false,
                                         splitCategories: [], completedAt: Date())
        let accounts = AccountsSettingsModel(store: store,
                                             accounts: OwnClientSettingsTests.Accounts(store: store, own: ["p"]))
        await accounts.load()
        await accounts.select(id: "p")
        XCTAssertEqual(accounts.ownClientIDs, ["p"], "the account must show its personal project")

        for (name, palette, look, scheme) in [("light", Palette.light, NSAppearance.Name.aqua, ColorScheme.light),
                                              ("dark", Palette.dark, .darkAqua, .dark)] {
            func framed<V: View>(_ v: V) -> some View {
                v.environment(\.palette, palette).environment(\.colorScheme, scheme)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
            // 1. The welcome screen's choice, as testers see it during the closed beta.
            try png(framed(SignInWayView(offer: .closedBeta, state: .none(trialUsed: false), choose: { _ in })
                        .frame(width: 720, height: 560)),
                    size: CGSize(width: 720, height: 560), look: look,
                    to: out.appendingPathComponent("setup-welcome-\(name).png"))
            // 2. "Run it yourself": the client step as it opens, where the downloaded file goes.
            try png(framed(OwnClientStepView(step: OwnClientStepModel(reader: reader, startOn: true),
                                             showsBuiltInLink: false)
                        .frame(width: 440).padding(24).frame(width: 488, height: 232, alignment: .top)),
                    size: CGSize(width: 488, height: 232), look: look,
                    to: out.appendingPathComponent("setup-client-\(name).png"))
            // 3. Settings > Accounts: the "Signs in through" row, cut from the form beside the list (headless,
            // the list's AppKit table does not draw anyway).
            let w = AccountsSettingsPane.width, h = AccountsSettingsPane.height
            try png(framed(AccountsSettingsPane(model: accounts, selection: "p").frame(width: w, height: h)),
                    size: CGSize(width: w, height: h),
                    crop: CGRect(x: AccountsSettingsPane.listWidth + 1, y: Self.signsInThroughTop,
                                 width: w - AccountsSettingsPane.listWidth - 1, height: 58),
                    look: look, to: out.appendingPathComponent("setup-accounts-\(name).png"))
        }
    }
}

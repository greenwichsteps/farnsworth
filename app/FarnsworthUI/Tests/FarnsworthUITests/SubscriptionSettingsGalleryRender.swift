import XCTest
import SwiftUI
@testable import FarnsworthUI

/// Settings > Subscription in every state (subscription plan, Task 11), at the Settings width. Each must fit the
/// tab's height with room to spare (the form must not scroll), and draws a picture when `FW_RENDER_DIR` asks.
@MainActor
final class SubscriptionSettingsGalleryRender: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func macs() -> [MacEntry] {
        [MacEntry(id: "me", model: "Mac mini (2024)", lastSeen: now),
         MacEntry(id: "h2", model: "MacBook Air (13-inch, M4, 2025)", lastSeen: now.addingTimeInterval(-2 * 3_600)),
         MacEntry(id: "h3", model: "MacBook Pro (16-inch, 2025)", lastSeen: now.addingTimeInterval(-40 * 86_400))]
    }

    private func states() -> [(String, FakeSubscription, Bool)] {
        [("none", FakeSubscription(state: .none(trialUsed: false)), false),
         ("none-not-offered", FakeSubscription(state: .none(trialUsed: false), offer: .closedBeta), false),
         ("none-unknown", FakeSubscription(state: .none(trialUsed: false), offer: .unknown), false),
         ("none-trial-used", FakeSubscription(state: .none(trialUsed: true), lastActionFailed: true), false),
         ("trial", FakeSubscription(state: .trial(daysLeft: 10, through: now)), false),
         ("trial-last-day", FakeSubscription(state: .trial(daysLeft: 1, through: now)), false),
         ("subscribed", FakeSubscription(state: .subscribed(through: now.addingTimeInterval(203 * 86_400)),
                                         paidThrough: now.addingTimeInterval(200 * 86_400),
                                         macs: macs(), thisMacHandle: "me"), false),
         ("subscribed-one-mac", FakeSubscription(state: .subscribed(through: now.addingTimeInterval(203 * 86_400)),
                                                 macs: [macs()[0]], thisMacHandle: "me"), false),
         ("comp", FakeSubscription(state: .subscribed(through: SubscriptionSettingsPane.compThrough),
                                   macs: Array(macs().prefix(2)), thisMacHandle: "me"), false),
         ("sign-in-email", FakeSubscription(state: .none(trialUsed: false)), true),
         ("sign-in-failed", FakeSubscription(state: .none(trialUsed: false),
                                             signInStep: .failed("That link or code is no longer valid. Ask for a new email.")), true),
         ("sign-in-code", FakeSubscription(state: .none(trialUsed: false), signInStep: .emailSent), true),
         ("sign-in-too-many", FakeSubscription(state: .none(trialUsed: false),
                                               signInStep: .tooManyMacs(Array(macs().dropFirst()) + [macs()[0]])), true),
         ("sign-in-choose", FakeSubscription(state: .none(trialUsed: false), signInStep: .chooseSubscription([
            SubscriptionOption(id: "s1", through: now.addingTimeInterval(200 * 86_400), comp: false,
                               macs: ["MacBook Air", "Mac mini"], current: true),
            SubscriptionOption(id: "s2", through: SubscriptionSettingsPane.compThrough, comp: true,
                               macs: ["MacBook Pro (16-inch, 2025)"], current: false),
            SubscriptionOption(id: "s3", through: now.addingTimeInterval(30 * 86_400), comp: false,
                               macs: [], current: false),
         ])), true)]
    }

    private func render(_ pane: some View, height: CGFloat, dark: Bool, png: String?) throws -> CGFloat {
        let host = NSHostingView(rootView: pane
            .belowToolbar()
            .environment(\.palette, dark ? .dark : .light)
            .environment(\.colorScheme, dark ? .dark : .light)
            .frame(width: SettingsView.width, height: height)
            .background(dark ? Color.black : Color.white))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: SettingsView.width, height: height)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        if let png, let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("\(png).png"))
        }
        // The lowest row that is not the background.
        let scale = CGFloat(rep.pixelsWide) / SettingsView.width
        for y in stride(from: rep.pixelsHigh - 1, through: 0, by: -1) {
            for x in 0 ..< rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let differs = dark ? (c.redComponent > 0.1 || c.greenComponent > 0.1 || c.blueComponent > 0.1)
                                   : (c.redComponent < 0.9 || c.greenComponent < 0.9 || c.blueComponent < 0.9)
                if differs { return CGFloat(y) / scale }
            }
        }
        return 0
    }

    func testEveryStateFitsItsTab() throws {
        let tab = SubscriptionSettingsPane.height
        for (name, model, signIn) in states() {
            let pane = SubscriptionSettingsPane(model: model, showingSignIn: signIn, now: now)
            let lowest = try render(pane, height: tab + 600, dark: false, png: nil)
            XCTAssertGreaterThan(lowest, 60, "\(name): the form did not draw")
            print("subscription-fit \(name) lowest=\(lowest) tab=\(tab)")
            XCTAssertLessThan(lowest, tab - 24, "\(name) runs to \(lowest)pt, within 24pt of its \(tab)pt tab")
        }
    }

    func testRenderEveryState() throws {
        guard ProcessInfo.processInfo.environment["FW_RENDER_DIR"] != nil else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        for (name, model, signIn) in states() {
            for dark in [false, true] {
                _ = try render(SubscriptionSettingsPane(model: model, showingSignIn: signIn, now: now),
                               height: SubscriptionSettingsPane.height, dark: dark,
                               png: "subscription-\(name)-\(dark ? "dark" : "light")")
            }
        }
    }
}

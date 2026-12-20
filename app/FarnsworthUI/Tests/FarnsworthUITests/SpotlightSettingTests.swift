import XCTest
import SwiftUI
@testable import FarnsworthUI

/// "Show mail in Spotlight" (GRE-578): on by default (founder, 2026-11-06), and the General pane still
/// fits its window with the new row, in both appearances.
@MainActor
final class SpotlightSettingTests: XCTestCase {
    func testOnByDefaultAndOffWhenTurnedOff() throws {
        let suite = "spotlight-setting-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(SpotlightSetting.isEnabled(defaults))
        defaults.set(false, forKey: SpotlightSetting.storageKey)
        XCTAssertFalse(SpotlightSetting.isEnabled(defaults))
        defaults.set(true, forKey: SpotlightSetting.storageKey)
        XCTAssertTrue(SpotlightSetting.isEnabled(defaults))
    }

    /// The pane asks the window for its fitting height; nothing may draw below it, light or dark.
    func testTheGeneralPaneWithTheSpotlightRowFitsLightAndDark() throws {
        for dark in [false, true] {
            let pane = GeneralSettingsPane()
            let asked = NSHostingView(rootView: pane.frame(width: SettingsView.width)).fittingSize.height
            let lowest = try lowestInk(pane, dark: dark, width: SettingsView.width, height: asked + 600,
                                       png: dark ? "settings-general-spotlight-dark" : "settings-general-spotlight-light")
            XCTAssertGreaterThan(lowest, 120, "the form did not draw (dark: \(dark))")
            XCTAssertLessThan(lowest, asked, "General runs to \(lowest)pt past its \(asked)pt (dark: \(dark))")
        }
    }

    private struct NeverAsked: MacContactsAccess {
        func status() -> MacContactsStatus { .notDetermined }
        func request() async -> Bool { false }
    }

    /// The lowest row of pixels that differs from the background, in points from the top.
    private func lowestInk<V: View>(_ view: V, dark: Bool, width: CGFloat, height: CGFloat, png name: String) throws -> CGFloat {
        let background: Color = dark ? .black : .white
        let host = NSHostingView(rootView: view
            .environment(\.palette, dark ? .dark : .light)
            .environment(\.colorScheme, dark ? .dark : .light)
            .frame(width: width, height: height)
            .background(background))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name).png"))
        }
        let scale = CGFloat(rep.pixelsWide) / width
        // The grouped form paints its own background over the whole frame (a mid grey in dark), so ink
        // is anything that differs from the bottom corner, which is always below the content here.
        let base = try XCTUnwrap(rep.colorAt(x: 0, y: rep.pixelsHigh - 1)?.usingColorSpace(.deviceRGB))
        for y in stride(from: rep.pixelsHigh - 1, through: 0, by: -1) {
            for x in 0 ..< rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if abs(c.redComponent - base.redComponent) > 0.06 || abs(c.greenComponent - base.greenComponent) > 0.06
                    || abs(c.blueComponent - base.blueComponent) > 0.06 { return CGFloat(y) / scale }
            }
        }
        return 0
    }
}

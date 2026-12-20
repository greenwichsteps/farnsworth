import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// The Add Account sheet's steps (founder, 2026-12-11, "Two steps, like welcome"): the two ways, each way's
/// services, and the wait for Google with "Google says Access blocked?" shut and opened. A picture, not a check: it
/// runs only when `FW_RENDER_DIR` asks for one.
@MainActor
final class AddAccountSheetRender: XCTestCase {
    private func shot<V: View>(_ caption: String, _ view: V) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(caption).font(.system(size: 15, weight: .semibold))
            view
                .fixedSize()
                .background(Color(nsColor: .windowBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.35)))
        }
    }

    private func model(_ step: (AccountsSettingsModel) async -> Void) async throws -> AccountsSettingsModel {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "first@example.com", sortIndex: 0))
        let m = AccountsSettingsModel(store: store, accounts: AddAccountStepsTests.Accounts(store: store, outcome: .hangs))
        await m.load()
        m.beginAdd()
        await step(m)
        return m
    }

    /// Continue to Google on Farnsworth's way, left waiting (the fake never answers).
    private func waiting() async throws -> AccountsSettingsModel {
        let m = try await model { $0.chooseAddWay(.ours) }
        Task { await m.continueAdd() }
        let deadline = Date().addingTimeInterval(2)
        while m.addStep != .waiting(.ours), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(m.addStep, .waiting(.ours))
        return m
    }

    func testRenderTheSteps() async throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        let mac = MacContactsSetting()
        let choice = try await model { _ in }
        let ours = try await model { $0.chooseAddWay(.ours) }
        let own = try await model { $0.chooseAddWay(.own) }
        let wait = try await waiting()
        for (name, palette, look) in [("light", Palette.light, NSAppearance.Name.aqua), ("dark", Palette.dark, .darkAqua)] {
            let grid = VStack(alignment: .leading, spacing: 32) {
                shot("1. How would you like to sign in? (closed beta)",
                     AddAccountSheet(model: choice, mac: mac, offer: .closedBeta, state: .none(trialUsed: false)))
                HStack(alignment: .top, spacing: 32) {
                    shot("2. Let us do it", AddAccountSheet(model: ours, mac: mac, offer: .closedBeta, state: .none(trialUsed: false)))
                    shot("2. Run it yourself", AddAccountSheet(model: own, mac: mac, offer: .closedBeta, state: .none(trialUsed: false)))
                }
                HStack(alignment: .top, spacing: 32) {
                    shot("3. Waiting for Google", AddAccountSheet(model: wait, mac: mac, offer: .closedBeta, state: .none(trialUsed: false)))
                    shot("3. \"Google says Access blocked?\" opened",
                         AddAccountSheet(model: wait, mac: mac, offer: .closedBeta, state: .none(trialUsed: false), revealsRefusal: true))
                }
            }
            .padding(32)
            .background(Color(nsColor: .underPageBackgroundColor))
            .environment(\.palette, palette)
            .environment(\.colorScheme, name == "dark" ? .dark : .light)
            let host = NSHostingView(rootView: grid)
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("add-account-\(name).png"))
        }
        wait.cancelAdd()
    }
}

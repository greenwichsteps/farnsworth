import XCTest
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// Settings > Notifications (GRE-586) in each permission state, one picture per appearance. A picture,
/// not a check: it runs only when `FW_RENDER_DIR` asks for one.
@MainActor
final class NotificationSettingsGalleryRender: XCTestCase {
    private struct Fixed: NotificationPermission {
        let value: NotificationAccess
        func access() async -> NotificationAccess { value }
        func request() async -> Bool { false }
    }

    func testRenderEveryPermissionState() async throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        let s = try MailStore()
        // The first signed in before the identity scopes (shows the sign-in line); the second has them
        // (shows the switch, on).
        try await s.upsertAccount(Account(id: Account.migratedID, email: "lee@greystoneco.example", sortIndex: 0,
                                          grantedScopes: AccountServices.gmailScopes.joined(separator: " ")))
        try await s.upsertAccount(Account(id: "second", email: "pat_quinn@gmail.com", sortIndex: 1,
                                          grantedScopes: AccountServices.requestedScopes([]).joined(separator: " ")))
        let push = UserDefaults(suiteName: "gallery-\(UUID().uuidString)")!
        push.set(true, forKey: PushRegistrar.enabledKey("second"))
        let accounts = AccountsSettingsModel(store: s, accounts: NoAccountManagement())
        await accounts.load()
        let defaults = NotificationDefaults.transient()
        defaults.set(.allMail, for: "second")
        var states: [(String, NotificationSettingsModel)] = []
        for (name, access) in [("Allowed", NotificationAccess.on(banners: true, sounds: true, badge: true)),
                               ("Never asked", .notAsked), ("Turned off", .off)] {
            let m = NotificationSettingsModel(permission: Fixed(value: access))
            await m.refresh()
            states.append((name, m))
        }
        for (name, palette, look) in [("light", Palette.light, NSAppearance.Name.aqua), ("dark", Palette.dark, .darkAqua)] {
            let view = HStack(alignment: .top, spacing: 24) {
                ForEach(Array(states.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.0).font(.system(size: 13, weight: .semibold))
                        NotificationSettingsPane(model: item.1)
                            .frame(width: SettingsView.width, height: SettingsView.notificationsHeight)
                        // Each account's own section, as Settings > Accounts > Account draws it.
                        Form {
                            ForEach(accounts.rows) { row in
                                AccountNotificationSection(model: accounts, row: row,
                                                           notificationDefaults: defaults, pushDefaults: push)
                            }
                        }
                        .formStyle(.grouped)
                        .frame(width: SettingsView.width, height: 360)
                    }
                }
            }
            .padding(20)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.palette, palette)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("notification-settings-\(name).png"))
        }
    }
}

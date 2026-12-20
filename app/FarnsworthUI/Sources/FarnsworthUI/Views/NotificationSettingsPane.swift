import AppKit
import SwiftUI

/// Settings > Notifications (GRE-586, founder, 2026-11-10, after another Mac mail app's): what macOS allows, a way
/// to turn it on, and the new-mail sound. Settings for the whole app only: each account's banners and
/// "Also while closed" are in Settings > Accounts > Account since 2026-12-01 (founder: accounts on the
/// account list), `AccountNotificationSection`.
struct NotificationSettingsPane: View {
    @Environment(\.notificationPermission) private var permission
    @AppStorage(NewMailSound.storageKey) private var newMailSound = NewMailSound.defaultValue
    /// Built from the environment's permission on first show, so the app target's live one is used.
    @State private var model: NotificationSettingsModel?

    init(model: NotificationSettingsModel? = nil) {
        _model = State(initialValue: model)
    }

    var body: some View {
        Form {
            LabeledContent("Alerts") {
                // One line, right-aligned as a form row's value is (founder, 2026-11-10).
                let access = model?.access ?? .unknown
                HStack(spacing: Space.s2) {
                    if access != .unknown {
                        Text(NotificationSettingsModel.alertsLine(access)).foregroundStyle(.secondary)
                    }
                    switch NotificationSettingsModel.button(access) {
                    case .turnOn(let prompt)?:
                        Button("Turn On…") {
                            if prompt { Task { await model?.turnOn() } } else { model?.openSystemSettings() }
                        }
                        .help(prompt ? "Asks macOS to allow Farnsworth's notifications"
                                     : "Opens Farnsworth in System Settings > Notifications")
                    case .manage?:
                        // Short, so the row stays one line beside "Banners, Sounds, Badge".
                        Button("Manage…") { model?.openSystemSettings() }
                            .help("Opens Farnsworth in System Settings > Notifications")
                    case nil:
                        EmptyView()
                    }
                }
            }
            // GRE-552, Apple Mail's "New messages sound", moved here from General: played by the
            // notification, so Focus still silences it. Heard as it is picked.
            Picker("New mail sound", selection: $newMailSound) {
                ForEach(NewMailSound.options, id: \.self) { value in
                    Text(NewMailSound.title(value)).tag(value)
                }
            }
            .onChange(of: newMailSound) { _, value in NewMailSound.preview(value) }

        }
        .formStyle(.grouped)
        .task {
            if model == nil { model = NotificationSettingsModel(permission: permission) }
            await model?.refresh()
        }
        // Back from System Settings: say what it is now.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model?.refresh() }
        }
    }
}

/// One account's notifications, in Settings > Accounts > Account (founder, 2026-12-01; a group per
/// account in Settings > Notifications from 2026-11-30): which new mail banners, and whether it still
/// does with Farnsworth closed (GRE-284). Both write the defaults the mailbox and push read fresh.
struct AccountNotificationSection: View {
    let model: AccountsSettingsModel
    let row: AccountsSettingsModel.Row
    let notificationDefaults: NotificationDefaults
    let pushDefaults: UserDefaults
    @Environment(SubscriptionModel.self) private var subscription: SubscriptionModel?
    @State private var choice: NotificationSetting
    @State private var closed: Bool

    init(model: AccountsSettingsModel, row: AccountsSettingsModel.Row,
         notificationDefaults: NotificationDefaults = .standard, pushDefaults: UserDefaults = .standard) {
        self.model = model
        self.row = row
        self.notificationDefaults = notificationDefaults
        self.pushDefaults = pushDefaults
        _choice = State(initialValue: notificationDefaults.setting(for: row.id))
        _closed = State(initialValue: NotificationSettingsModel.notifyWhileClosed(row.id, defaults: pushDefaults))
    }

    var body: some View {
        Section("Notifications") {
            Picker(selection: Binding(get: { choice },
                                      set: { value in
                                          choice = value
                                          notificationDefaults.set(value, for: row.id)
                                      })) {
                ForEach(NotificationSetting.allCases) { Text($0.title).tag($0) }
            } label: {
                Text(NotificationSettingsModel.bannersTitle)
                Text(NotificationSettingsModel.bannersDetail)
            }
            let closedEnabled = NotificationSettingsModel.closedSwitchEnabled(choice)
            if model.ownClientIDs.contains(row.id) {
                // The relay trusts only Farnsworth's client (`app/own-client-design.md`).
                Toggle(isOn: .constant(false)) {
                    Text(NotificationSettingsModel.notifyWhileClosedTitle)
                    Text(NotificationSettingsModel.ownClientLine)
                }
                .disabled(true)
            } else if subscription?.blocksClosedNotifications == true {
                // The relay refuses this Mac's registrations (Settings > Subscription has the way out).
                Toggle(isOn: .constant(false)) {
                    Text(NotificationSettingsModel.notifyWhileClosedTitle)
                    Text(NotificationSettingsModel.noEntitlementLine)
                }
                .disabled(true)
            } else if NotificationSettingsModel.needsIdentitySignIn(grantsIdentity: row.grantsIdentity) {
                LabeledContent {
                    HStack(spacing: Space.s2) {
                        if NotificationSettingsModel.signInRow(rowID: row.id, signingInAgain: model.signingInAgain) == .waiting {
                            ProgressView().controlSize(.small)
                            Button("Cancel") { model.cancelSignInAgain() }
                        } else {
                            Button("Sign In Again…") { Task { await model.connectIdentity(id: row.id) } }
                                .disabled(model.signingInAgain != nil || !closedEnabled)
                        }
                    }
                } label: {
                    Text(NotificationSettingsModel.notifyWhileClosedTitle)
                    Text(NotificationSettingsModel.signInLine)
                }
            } else {
                Toggle(NotificationSettingsModel.notifyWhileClosedTitle,
                       isOn: Binding(get: { closed },
                                     set: { value in
                                         closed = value
                                         NotificationSettingsModel.setNotifyWhileClosed(value, for: row.id, defaults: pushDefaults)
                                     }))
                    .disabled(!closedEnabled)
            }
        }
    }
}

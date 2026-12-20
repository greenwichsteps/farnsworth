import SwiftUI
import MailStore

/// The Account Added sheet, and the same controls for Settings > Accounts > Edit Account (GRE-384).
///
/// Presented from coordinator or pane STATE (`MailboxCoordinator.accountSetup`,
/// `AccountsSettingsModel.setup`), never from view-local `@State`, so the mailbox window's copy can
/// join `isModalPresented`. `onCancel` is nil for the Account Added form, which then has no Cancel and
/// cannot be dismissed interactively: Continue with the defaults is how a user declines.
struct AccountSetupSheet: View {
    @Bindable var model: AccountSetupModel
    @Environment(\.notificationPermission) private var permission
    let onConfirm: () -> Void
    let onCancel: (() -> Void)?

    static let width: CGFloat = 420

    static func notificationsCaption(_ setting: NotificationSetting) -> String {
        switch setting {
        case .inbox: "New mail in the Inbox. A Categorized Inbox's tabs do not notify."
        case .allMail: "New mail anywhere except Spam and Trash, including mail filtered out of the Inbox."
        case .none: "No notifications from this account. The Dock badge still counts its Inbox."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s4) {
            Text(model.title)
                .font(DSFont.sans(FontSize.lg, weight: .semibold))

            HStack(spacing: Space.s3) {
                SenderAvatar(name: model.name ?? "", address: model.address, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    if let name = model.name, !name.isEmpty {
                        Text(name).font(DSFont.sans(FontSize.base, weight: .medium))
                    }
                    Text(model.address)
                        .font(DSFont.sans(FontSize.sm))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .lineLimit(1)
                .truncationMode(.middle)
            }

            VStack(alignment: .leading, spacing: Space.s1) {
                Text("Description").font(DSFont.sans(FontSize.sm, weight: .medium))
                TextField("Description", text: $model.nickname, prompt: Text(model.address))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                Text("Shown in the account picker and in Settings in place of the address.")
                    .font(DSFont.sans(FontSize.xs))
                    .foregroundStyle(.secondary)
                    // Wraps rather than truncating (the sheet is a fixed width), and takes the full
                    // width first so it does not break early.
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: Space.s2) {
                Toggle("Categorized Inbox", isOn: $model.categorizedInbox)
                    .toggleStyle(.switch)
                Text("Show some kinds of mail in tabs of their own. Everything else stays in the Inbox.")
                    .font(DSFont.sans(FontSize.xs))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Only the four tabs that can split out. Primary is not listed: it is what the Inbox
                // keeps, and a ticked Primary inside "these tabs" read as Primary being split out.
                // One row, as Settings > Accounts has them: four rows made the sheet 474 pt tall, taller
                // than the shortest mailbox window (440), and it hung below the window (2026-11-10 review).
                // The tabs only while it is on, as in Settings > Accounts (founder, 2026-12-04).
                if model.categorizedInbox {
                    HStack(spacing: Space.s4) {
                        ForEach(MailCategory.splittable, id: \.self) { category in
                            Toggle(category.displayName, isOn: Binding(
                                get: { model.splitCategories.contains(category) },
                                set: { model.setSplit(category, $0) }))
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }

            VStack(alignment: .leading, spacing: Space.s1) {
                Picker("Notifications", selection: $model.notifications) {
                    ForEach(NotificationSetting.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .fixedSize()
                Text(Self.notificationsCaption(model.notifications))
                    .font(DSFont.sans(FontSize.xs))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let errorMessage = model.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)   // copyable (founder, 2026-11-03)
            }

            HStack {
                Spacer()
                if let onCancel {
                    Button("Cancel", action: onCancel)
                        .keyboardShortcut(.cancelAction)
                }
                Button(model.confirmTitle) {
                    // GRE-586: ask for permission now, while the user is here, not when the first
                    // notification is due (nobody may be there to answer; nothing then posts).
                    let purpose = model.purpose, setting = model.notifications, permission = self.permission
                    Task {
                        if NotificationSettingsModel.asksAfterSetup(purpose: purpose, setting: setting,
                                                                    access: await permission.access()) {
                            _ = await permission.request()
                        }
                    }
                    onConfirm()
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isSaving)
            }
        }
        .padding(Space.s5)
        .frame(width: Self.width)
        .interactiveDismissDisabled(onCancel == nil)
    }
}

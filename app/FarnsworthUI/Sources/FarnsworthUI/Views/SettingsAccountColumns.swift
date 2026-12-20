import SwiftUI
import MailStore

/// Settings tabs that are about ONE account at a time (Labels, Filters, Vacation): the accounts listed on
/// the left, the chosen account's settings on the right, as Settings > Accounts lays them out (founder,
/// 2026-11-10: one way to choose an account across Settings). Replaces the pop-up each tab had.
///
/// The list shows even with one account, so every tab reads the same and says whose settings these are.
struct SettingsAccountColumns<Detail: View>: View {
    let accounts: [Account]
    let selection: Binding<String?>
    /// Off while the tab cannot switch (Vacation mid-save).
    var canSwitch = true
    @ViewBuilder let detail: () -> Detail

    /// A tab with the list is as wide as Settings > Accounts; its height is its own.
    static var width: CGFloat { AccountsSettingsPane.width }
    static var height: CGFloat { 560 }

    var body: some View {
        // Below a separator, as Apple Mail's Settings: two scroll views reaching up under the toolbar
        // each get their own scroll pocket there, and the one under the pointer brightens, so the strip
        // changed color one column at a time (SettingsToolbarPocketTests).
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 0) {
                List(selection: selection) {
                    ForEach(accounts, id: \.id) { account in
                        SettingsAccountListRow(title: account.title, address: account.email ?? account.id)
                            .tag(account.id)
                    }
                }
                .textSelection(.disabled)
                .disabled(!canSwitch)
                .frame(width: AccountsSettingsPane.listWidth)
                Divider()
                detail()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// An account in a Settings list: its title, and the address under it when the title is a nickname.
/// The same lines as Settings > Accounts' rows, without their sync state and sign-in controls.
struct SettingsAccountListRow: View {
    let title: String
    let address: String

    /// A row at least as tall as a grouped form's rows beside it (38 pt measured): a one-line account
    /// row was about 24 and read as cramped next to them (founder, 2026-11-10).
    static let minHeight: CGFloat = 38

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).lineLimit(1)
            if title != address {
                Text(address)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(minHeight: Self.minHeight - 8, alignment: .leading)
        // The same inset as Settings > Accounts' rows (`AccountRow`).
        .padding(.horizontal, Space.s1)
    }
}

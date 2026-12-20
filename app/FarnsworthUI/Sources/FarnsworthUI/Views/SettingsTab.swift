import SwiftUI

/// Settings' tabs, so something outside the window (the trial card) can ask for one. macOS keeps the last tab
/// a Settings window showed, so without a selection "Sign in to Farnsworth" would open wherever it was left.
///
/// The cases are in the window's order (founder, 2026-12-09: Subscription right of General), and `SettingsView`
/// declares its tabs in this same order.
enum SettingsTab: String, CaseIterable, Hashable {
    case general, subscription, accounts, notifications, viewing, signatures, labels, filters

    /// What Settings shows: the tab asked for, else General (founder, 2026-12-09: Subscription only when
    /// something asks for it, the trial card or a `farnsworth:` link). A tab that is not there (Subscription
    /// needs our Google client; Accounts, Labels and Filters need the store) falls back to General too.
    static func effective(_ requested: SettingsTab?, available: Set<SettingsTab>) -> SettingsTab {
        if let requested, available.contains(requested) { return requested }
        return .general
    }
}

/// The one place the requested tab is held, shared by every Settings window and the card. A presentation
/// preference only, never saved.
@MainActor
@Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var requested: SettingsTab?
    /// Opens Settings from outside a view (a `farnsworth:` link handled by the subscription model). SwiftUI
    /// hands out `openSettings` only through a view's environment, so a mailbox window registers it
    /// (`registersSettingsOpener()`); nil until one has appeared.
    @ObservationIgnored var openSettings: (@MainActor () -> Void)?
    func show(_ tab: SettingsTab) { requested = tab }
    /// Settings, on the Subscription tab.
    func showSubscription() {
        show(.subscription)
        openSettings?()
    }
}

extension View {
    /// Lets code outside a view open Settings (`SettingsNavigation.openSettings`). For the mailbox window.
    public func registersSettingsOpener() -> some View { modifier(SettingsOpenerRegistration()) }
}

private struct SettingsOpenerRegistration: ViewModifier {
    @Environment(\.openSettings) private var openSettings
    func body(content: Content) -> some View {
        content.onAppear {
            let open = openSettings
            SettingsNavigation.shared.openSettings = { open() }
        }
    }
}

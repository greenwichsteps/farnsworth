import Foundation

/// GRE-635: the copy and the System Settings address behind Settings > General's Focus row (in This Mac). An app
/// cannot add its own Focus filter; a person does it in System Settings, so the row says how and opens
/// the pane. One place so a test can pin both (founder-approved wording).
enum FocusSettingsLink {
    static let label = "Focus"
    static let line = "Pause accounts during a Focus: in System Settings, open a Focus, choose Add Filter, and add Farnsworth's Pause Accounts."
    static let button = "Open Focus Settings\u{2026}"
    static let url = URL(string: "x-apple.systempreferences:com.apple.Focus-Settings.extension")!
}

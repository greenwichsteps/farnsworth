import Foundation

/// Which keyboard shortcuts the mailbox answers to (GRE-404, founder 2026-10-14). Presentation state on
/// this Mac, A-001-clean like `MarkReadSetting`.
///
/// Two presets: the Mac's usual shortcuts, and those plus Gmail's. The Gmail preset ADDS single keys while the list or an
/// email has focus (`MailboxKeyRouter`); it moves no ⌘ shortcut, so the menus are identical in both.
public enum KeyboardPreset: String, CaseIterable, Identifiable, Sendable {
    /// The menu shortcuts only, Apple Mail's set.
    case mac
    /// The menu shortcuts plus Gmail's single keys.
    case gmail

    /// The `@AppStorage` key. Renaming it would silently reset every user's choice, so a test pins it.
    public static let storageKey = "keyboardPreset"
    public static let defaultValue = KeyboardPreset.mac

    /// What the user chose, read straight from the defaults `@AppStorage` writes.
    public static var stored: KeyboardPreset { stored(in: .standard) }

    /// The same read from a given defaults, so a test can use its own suite (GRE-582: the standard
    /// domain under `swift test` is shared with every other test process running at the same time).
    public static func stored(in defaults: UserDefaults) -> KeyboardPreset {
        defaults.string(forKey: storageKey).flatMap(KeyboardPreset.init(rawValue:)) ?? defaultValue
    }

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mac: "Mac"
        case .gmail: "Gmail"
        }
    }

    /// One line under the picker: what Gmail mode does, and where.
    public static let caption =
        "Gmail adds single keys like e (archive) and j/k (next/previous) while the message list or an email has focus."
}

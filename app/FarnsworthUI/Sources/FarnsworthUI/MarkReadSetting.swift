import Foundation

/// When opening a message marks it read (founder, 2026-09-29, parity with other Mac mail apps). Presentation state
/// on this Mac, A-001-clean like `RemoteImageSetting`: the READ state itself still lives in Gmail.
public enum MarkReadSetting: String, CaseIterable, Identifiable, Sendable {
    /// As soon as it opens: Gmail's own behaviour, and what the app always did.
    case immediately
    /// Once it has stayed open for `delay`; moving on sooner leaves it unread, so arrowing past a
    /// message on the way to another does not read it. One second added 2026-11-28 (founder).
    case afterOneSecond
    /// Stored as "afterDelay", its name from before the 1-second choice: changing the raw value would
    /// silently move everyone who picked it back to the default.
    case afterTwoSeconds = "afterDelay"
    /// Never on opening; only Mark as Read does it.
    case manually

    /// The `@AppStorage` key. Renaming it would silently reset every user's choice, so a test pins it.
    public static let storageKey = "markReadOnOpen"
    public static let defaultValue = MarkReadSetting.immediately

    /// What the user chose, read straight from the defaults `@AppStorage` writes.
    public static var stored: MarkReadSetting {
        UserDefaults.standard.string(forKey: storageKey).flatMap(MarkReadSetting.init(rawValue:)) ?? defaultValue
    }

    public var id: String { rawValue }

    /// How long an opened message must stay open to be read; nil for the choices that do not wait.
    public var delay: Duration? {
        switch self {
        case .afterOneSecond: .seconds(1)
        case .afterTwoSeconds: .seconds(2)
        case .immediately, .manually: nil
        }
    }

    public var title: String {
        switch self {
        case .immediately: "Immediately"
        case .afterOneSecond: "After 1 second"
        case .afterTwoSeconds: "After 2 seconds"
        case .manually: "Manually"
        }
    }
}

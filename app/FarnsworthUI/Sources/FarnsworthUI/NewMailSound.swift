import AppKit

/// The sound a new-mail notification plays (GRE-552; Apple Mail's "New messages sound"). Stored on
/// this Mac: how the app sounds, not part of any mail (A-001).
///
/// Played BY the notification, never by the app, so Focus and Do Not Disturb still silence it.
public enum NewMailSound {
    public static let storageKey = "newMailSound"
    public static let none = "none"
    public static let systemDefault = "default"
    public static let defaultValue = systemDefault
    /// The standard sounds in /System/Library/Sounds on every Mac this ships on (macOS 15+).
    public static let named = ["Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Morse",
                               "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink"]
    /// A banner sounds only when none went out this long before it, so a burst chimes once (founder,
    /// 2026-11-25). `PacedNotifications` and the notification extension both follow it.
    public static let quietBeforeChime: TimeInterval = 30
    public static var options: [String] { [none, systemDefault] + named }

    public static func title(_ value: String) -> String {
        switch value {
        case none: "None"
        case systemDefault: "macOS Default"
        default: value
        }
    }

    public enum Choice: Equatable, Sendable {
        case none, systemDefault, named(String)
    }

    /// What a stored value means. Anything unknown (a sound since removed, a typo) is the default,
    /// never silence: a missed email is the worse surprise.
    public static func choice(_ stored: String?) -> Choice {
        switch stored {
        case none: .none
        case let name? where named.contains(name): .named(name)
        default: .systemDefault
        }
    }

    /// What picking a sound in Settings plays, so it can be heard before it is chosen.
    @MainActor
    public static func preview(_ value: String) {
        switch choice(value) {
        case .none: break
        case .systemDefault: NSSound.beep()
        case .named(let name): NSSound(named: NSSound.Name(name))?.play()
        }
    }
}

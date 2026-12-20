import Foundation

/// Which new mail of ONE account posts a notification (founder, 2026-09-29, parity with other Mac mail apps).
///
/// Client-local, and A-001 allows it: this is how this Mac presents mail, not state about the mail.
/// Gmail has no notion of it to keep in step with.
public enum NotificationSetting: String, CaseIterable, Identifiable, Sendable {
    /// Unread mail arriving in the Inbox the list shows (a Categorized Inbox's tabs excluded). What
    /// every account did before this setting existed, so it is the default.
    case inbox
    /// Unread mail arriving anywhere but spam and trash: mail a filter skipped the Inbox with too.
    case allMail
    /// Nothing. The Dock badge still counts the Inbox. Titled "Off": "None" beside an address read as
    /// "no mailbox" (founder, 2026-11-30).
    case none

    public static let defaultValue = NotificationSetting.inbox

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .inbox: "Inbox only"   // founder, 2026-12-08: beside "All Mail", it says what it leaves out
        case .allMail: "All Mail"
        case .none: "Off"
        }
    }
}

/// Where each account's `NotificationSetting` is kept: UserDefaults in the app, memory in tests.
/// The same shape as `ScopeDefaults`, for the same reason.
public struct NotificationDefaults: Sendable {
    private let read: @Sendable (String) -> String?
    private let write: @Sendable (String, String) -> Void

    public init(read: @escaping @Sendable (String) -> String?, write: @escaping @Sendable (String, String) -> Void) {
        self.read = read; self.write = write
    }

    static func key(_ accountId: String) -> String { "notifications.\(accountId)" }

    public static let standard = NotificationDefaults(
        read: { UserDefaults.standard.string(forKey: key($0)) },
        write: { UserDefaults.standard.set($1, forKey: key($0)) })

    /// In-memory, for tests.
    public static func transient() -> NotificationDefaults {
        let box = Box()
        return NotificationDefaults(read: { box[$0] }, write: { box[$0] = $1 })
    }

    /// An account nobody has chosen for, or a value this build does not know, reads as the default.
    public func setting(for accountId: String) -> NotificationSetting {
        read(accountId).flatMap(NotificationSetting.init(rawValue:)) ?? .defaultValue
    }

    public func set(_ setting: NotificationSetting, for accountId: String) {
        write(accountId, setting.rawValue)
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String: String] = [:]
        subscript(key: String) -> String? {
            get { lock.lock(); defer { lock.unlock() }; return stored[key] }
            set { lock.lock(); defer { lock.unlock() }; stored[key] = newValue }
        }
    }
}

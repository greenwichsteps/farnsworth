import Foundation
import MailStore

/// Which accounts a macOS Focus has paused (GRE-635), and what the person has done about it.
///
/// One owner for the question, so the sidebar, the list and the notifier cannot disagree about it.
public struct FocusPause: Codable, Equatable, Sendable {
    /// Account ids the active Focus names. May hold ids of accounts since removed; those match nothing.
    public var paused: Set<String>
    /// Paused accounts the person opened anyway. They are viewable, never part of All Accounts.
    public var overridden: Set<String>
    /// Show Anyway, for when every account is paused: everything is visible until the Focus ends.
    public var showingAnyway: Bool

    public init(paused: Set<String> = [], overridden: Set<String> = [], showingAnyway: Bool = false) {
        self.paused = paused; self.overridden = overridden; self.showingAnyway = showingAnyway
    }

    public static let none = FocusPause()

    /// True when the account should be dimmed and asked about before opening.
    public func hides(_ id: String) -> Bool {
        paused.contains(id) && !overridden.contains(id) && !showingAnyway
    }

    /// Notifications stay off for a paused account however it is viewed. The badge is not this
    /// question: it follows the shown scope, so it counts an overridden account while that is shown.
    public func silences(_ id: String) -> Bool { paused.contains(id) }

    public func everyAccountPaused(known: [Account]) -> Bool {
        !known.isEmpty && known.allSatisfy { paused.contains($0.id) }
    }

    /// A different Focus list is a new Focus, so earlier overrides do not carry over.
    public func starting(paused newPaused: Set<String>) -> FocusPause {
        newPaused == paused ? self : FocusPause(paused: newPaused)
    }
}

/// Where the pause survives a relaunch; same seam as `ScopeDefaults`.
public struct FocusPauseDefaults: Sendable {
    public static let key = "focusPause"
    private let read: @Sendable () -> Data?
    private let write: @Sendable (Data) -> Void

    public init(read: @escaping @Sendable () -> Data?, write: @escaping @Sendable (Data) -> Void) {
        self.read = read; self.write = write
    }

    public static let standard = FocusPauseDefaults(
        read: { UserDefaults.standard.data(forKey: key) },
        write: { UserDefaults.standard.set($0, forKey: key) })

    public static func transient() -> FocusPauseDefaults {
        let box = Box()
        return FocusPauseDefaults(read: { box.value }, write: { box.value = $0 })
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Data?
        var value: Data? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
    }

    public func load() -> FocusPause {
        guard let data = read(), let pause = try? JSONDecoder().decode(FocusPause.self, from: data) else { return .none }
        return pause
    }

    public func save(_ pause: FocusPause) {
        if let data = try? JSONEncoder().encode(pause) { write(data) }
    }
}

public extension MailboxScope {
    /// All Accounts leaves out every paused account, overridden or not: an override makes an account
    /// choosable, it never widens All. Show Anyway brings everything back.
    static func accountIDs(for scope: MailboxScope, known: [Account], pause: FocusPause) -> Set<String> {
        switch scope {
        case .all:
            let ids = Set(known.map(\.id))
            return pause.showingAnyway ? ids : ids.subtracting(pause.paused)
        case .account: return accountIDs(for: scope, known: known)
        }
    }

    /// The scope to query with: a chosen account that is paused (and not overridden) shows All instead.
    static func effective(_ chosen: MailboxScope, known: [Account], pause: FocusPause) -> MailboxScope {
        let scope = resolve(chosen, against: known)
        guard case .account(let id) = scope else { return scope }
        return pause.hides(id) ? .all : scope
    }
}

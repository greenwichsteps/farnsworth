import Foundation
import MailStore

/// Which accounts the mailbox is showing (GRE-205).
///
/// **This is the sidebar's outer scope, and it is deliberately NOT a profile entity.** The approved
/// parent design argued profiles cannot be deferred because the profile is the sidebar's outer scope;
/// that is right about the scope and wrong about the entity. This re-roots the sidebar exactly as
/// hard while omitting only arbitrary named groups, which first matter at three accounts. Upgrading
/// to real profiles later means adding a table and letting the picker list groups, with the
/// re-rooting already paid.
///
/// It is never a `Bool`. A `unified: Bool` would encode the grouping shape into every call site, which
/// is the mistake the parent design's section 3 exists to avoid.
public enum MailboxScope: Hashable, Sendable {
    case all
    case account(String)
}

public extension MailboxScope {
    /// Every account in scope. `.all` means every account the store knows, which IS the unified view.
    ///
    /// An empty result is meaningful and must stay possible: a scope naming an account that is gone
    /// resolves to nothing rather than silently widening to everything, because a query that quietly
    /// shows MORE mail than asked for is the failure mode this whole slice exists to prevent.
    /// `resolve` is what turns that into `.all`, at the one place that owns the scope.
    static func accountIDs(for scope: MailboxScope, known: [Account]) -> Set<String> {
        switch scope {
        case .all: return Set(known.map(\.id))
        case .account(let id): return known.contains { $0.id == id } ? [id] : []
        }
    }

    /// The scope to actually use, given what the store now holds.
    ///
    /// An account can be removed between launches, so a persisted `.account(id)` can name a mailbox
    /// that no longer exists. Falling back to `.all` is the only answer that leaves the user looking
    /// at mail rather than at an empty list with no way to understand why.
    static func resolve(_ stored: MailboxScope, against known: [Account]) -> MailboxScope {
        switch stored {
        case .all: return .all
        case .account(let id): return known.contains { $0.id == id } ? stored : .all
        }
    }

    /// A flat string, because this goes in UserDefaults and a `Codable` blob there is harder to read
    /// when someone is debugging why a mailbox looks empty.
    var storedValue: String {
        switch self {
        case .all: return "all"
        case .account(let id): return "account:\(id)"
        }
    }

    /// Fails rather than defaults. `.account("")` is an id no account can have, so a truncated value
    /// must read as "no opinion" and let the caller choose `.all`.
    init?(storedValue: String?) {
        guard let storedValue else { return nil }
        if storedValue == "all" { self = .all; return }
        let prefix = "account:"
        guard storedValue.hasPrefix(prefix) else { return nil }
        let id = String(storedValue.dropFirst(prefix.count))
        guard !id.isEmpty else { return nil }
        self = .account(id)
    }
}

/// Where the scope is persisted.
///
/// A tiny seam rather than `UserDefaults.standard` directly, because four tests need a scope that
/// survives one coordinator and dies with the test. `@AppStorage` is not usable here: the scope is
/// owned by `MailboxCoordinator`, which is a model, not a view.
public struct ScopeDefaults: Sendable {
    public static let key = "mailboxScope"
    private let read: @Sendable () -> String?
    private let write: @Sendable (String) -> Void

    public init(read: @escaping @Sendable () -> String?, write: @escaping @Sendable (String) -> Void) {
        self.read = read; self.write = write
    }

    public static let standard = ScopeDefaults(
        read: { UserDefaults.standard.string(forKey: key) },
        write: { UserDefaults.standard.set($0, forKey: key) })

    /// In-memory, for tests. Shared between two coordinators the way UserDefaults is shared between
    /// two launches, which is the only reason the relaunch test can exist.
    public static func transient() -> ScopeDefaults {
        let box = Box()
        return ScopeDefaults(read: { box.value }, write: { box.value = $0 })
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        var value: String? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); defer { lock.unlock() }; stored = newValue }
        }
    }

    func load() -> MailboxScope { MailboxScope(storedValue: read()) ?? .all }
    func save(_ scope: MailboxScope) { write(scope.storedValue) }
}

/// What the sidebar's scope control says, kept pure so the rules are tested without a view.
public enum ScopePicker {
    /// Nothing to choose between with one account, so nothing is drawn. Matches the parent design's
    /// rule that no profile tabs appear for a single profile.
    public static func isDrawn(known: [Account]) -> Bool { known.count > 1 }

    public static let allTitle = "All Accounts"

    /// The second line under an account a Focus has paused (GRE-635). The system does not tell a
    /// Focus filter which Focus it belongs to, so the note cannot name it.
    public static let pausedNote = "Paused by Focus"

    /// An account with no resolved address yet falls back to its id rather than rendering blank, and a
    /// scope naming an account that is gone titles as All, matching what `MailboxScope.resolve` will
    /// have already done to it.
    ///
    /// A nickname, when set, names the account in place of its address (GRE-384).
    public static func title(for scope: MailboxScope, known: [Account]) -> String {
        switch scope {
        case .all: return allTitle
        case .account(let id):
            guard let account = known.first(where: { $0.id == id }) else { return allTitle }
            return account.title
        }
    }

    /// A menu item's title: macOS menus draw only the first Text, so the paused note is part of the
    /// title. An overridden or shown-anyway account is still paused (notifications stay off), so it
    /// stays marked.
    public static func menuTitle(for id: String, known: [Account], pause: FocusPause) -> String {
        let base = title(for: .account(id), known: known)
        return pause.silences(id) ? "\(base) (\(pausedNote))" : base
    }

    /// One choice in Go's account section: what it selects, its title, and its ⌃⌘ digit (nil past nine).
    public struct GoMenuEntry: Hashable, Sendable {
        public let scope: MailboxScope
        public let title: String
        public let digit: Int?
    }

    /// Go's account section (founder, 2026-12-04): the picker is the sidebar's first row and scrolls
    /// away, so the menu bar switches too. All Accounts on ⌃⌘0, then each account in the picker's
    /// order on ⌃⌘1 to ⌃⌘9, titled as the picker titles them. Empty when the picker is not drawn.
    public static func goMenuEntries(known: [Account], pause: FocusPause) -> [GoMenuEntry] {
        guard isDrawn(known: known) else { return [] }
        let accounts = known.enumerated().map { index, account in
            GoMenuEntry(scope: .account(account.id), title: menuTitle(for: account.id, known: known, pause: pause),
                        digit: index < 9 ? index + 1 : nil)
        }
        return [GoMenuEntry(scope: .all, title: allTitle, digit: 0)] + accounts
    }
}

/// What the app says when a macOS Focus has paused accounts (GRE-635), in one place.
public enum FocusPausedCopy {
    /// The list, in place of the mail, when every account is paused.
    public static let everyAccountMessage = "Your accounts are paused by your current Focus."
    public static let showAnyway = "Show Anyway"

    /// "Show it anyway?", for choosing one paused account. `title` is the account as the scope popup
    /// names it (`Account.title`).
    public static func alertTitle(_ title: String) -> String {
        "\(title) is paused by your current Focus. Show it anyway?"
    }
    public static let alertMessage = "Its notifications stay off until the Focus ends."
    public static let alertConfirm = "Show"
}

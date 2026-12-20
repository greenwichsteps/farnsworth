import Foundation
import Security

// Where the OAuth refresh tokens live: the shared data-protection keychain, falling back to the
// login keychain (GRE-284 step 2).
public enum Keychain {
    /// Where one account's refresh token lives (GRE-205).
    ///
    /// **The first account keeps the old key, and that is the whole point of this function.** The
    /// token was stored under a bare `"refresh_token_compose"` when there could only be one account,
    /// and it is still there on the founder's machine. Renaming it would make the existing token
    /// unreachable, forcing a re-consent nobody asked for — and in Testing publishing status a
    /// re-consent is the very thing that costs a week of token life.
    ///
    /// Grandfathering the legacy key is the same move the store migration makes for existing rows:
    /// what is already on disk keeps working, and only a SECOND account needs a new name.
    ///
    /// **The prefix is what keeps the two branches from ever meeting.** An account id is appended to
    /// `account_`, so no id at all can spell `refresh_token_compose` and steal the first account's
    /// token; a bare `refresh_token_\(id)` would be reachable by an account whose id happened to be
    /// `compose`. Today's ids make that unlikely, but "unlikely" is a property of the id generator,
    /// which this function does not own, and the failure it buys is one account silently signed in as
    /// another. A fixed prefix makes the collision impossible instead of improbable.
    static let legacyRefreshTokenAccount = "refresh_token_compose"
    public static func refreshTokenAccount(forAccountID id: String, legacyID: String) -> String {
        id == legacyID ? legacyRefreshTokenAccount : "refresh_token_account_\(id)"
    }

    /// Where tokens are read and written. Production uses the real keychains; tests swap in
    /// in-memory stores so nothing touches the real keychain.
    static var stores: (shared: any SecretStore, login: any SecretStore) {
        get { storesBox.withLock { $0 } }
        set { storesBox.withLock { $0 = newValue } }
    }
    private static let storesBox = LockedBox<(shared: any SecretStore, login: any SecretStore)>(
        (shared: KeychainStore.shared, login: KeychainStore.login))

    /// Writes the shared keychain first. Only when that copy reads back equal is the login copy
    /// deleted; otherwise the login keychain gets the token, as it did before step 2 (a build
    /// without the shared-group entitlement always lands here).
    static func set(_ value: String, account: String) {
        let s = stores
        if s.shared.set(value, account: account), s.shared.get(account) == value,
           deleteLoginCopy(of: value, account: account, stores: s) == .sharedKept {
            return
        }
        // A shared copy that is not this value (a write that read back wrong) would shadow the
        // login copy on every read, so it goes before the login keychain takes the token.
        if s.shared.get(account) != nil, s.shared.get(account) != value { s.shared.delete(account) }
        s.login.set(value, account: account)
    }

    /// Deletes the login copy of a token whose shared copy was just proven equal, then proves the
    /// shared copy survived the delete. The design assumes a login-keychain query never matches a
    /// data-protection item; if one ever did, the delete would leave the token in neither place.
    /// So on any doubt the token is written back to the login keychain and this returns false.
    private enum LoginDelete { case sharedKept, restoredToLogin, lost }

    private static func deleteLoginCopy(
        of value: String, account: String,
        stores s: (shared: any SecretStore, login: any SecretStore)
    ) -> LoginDelete {
        s.login.delete(account)
        let survivor = s.shared.get(account)
        if survivor == value { return .sharedKept }
        // Gone, or something else: remove anything that would shadow the login copy, then put
        // the token back where it was.
        if survivor != nil { s.shared.delete(account) }
        return s.login.set(value, account: account) ? .restoredToLogin : .lost
    }

    /// For the notification extension: reads and writes the shared keychain only. A login-keychain
    /// item's access list names the app, so another process reading it can ask the user to allow
    /// access, and the extension runs with the app quit and nobody expecting a dialog. A token not
    /// yet moved reads as no token (the extension then shows "New mail").
    public static func useSharedKeychainOnly() {
        stores = (shared: stores.shared, login: NoSecretStore())
    }

    /// Deletes from both keychains.
    static func delete(account: String) {
        let s = stores
        s.shared.delete(account)
        s.login.delete(account)
    }

    /// The shared copy if there is one, else the login copy. Reading never migrates;
    /// `migrateToShared` is the only path that moves a token.
    static func get(account: String) -> String? {
        let s = stores
        return s.shared.get(account) ?? s.login.get(account)
    }

    /// Every refresh-token keychain name starts with this (`refreshTokenAccount`).
    public static let refreshTokenPrefix = "refresh_token_"

    public struct ReclassCounts: Equatable, Sendable {
        public let moved: Int
        public let already: Int
        public let failed: Int
        public init(moved: Int, already: Int, failed: Int) {
            self.moved = moved; self.already = already; self.failed = failed
        }
    }

    /// An item needs moving when its stored class is not the store's own.
    static func needsReclass(storedClass: String, writeClass: String) -> Bool { storedClass != writeClass }

    /// Founder 2026-11-30 (ruling R9): moves each refresh token in the shared group that an older
    /// build wrote WhenUnlocked to the store's class (after first unlock), so the notification
    /// extension can read it on a locked Mac. Run at every launch; an item already in the class is
    /// only read (its attributes), never written, so a second run writes nothing.
    ///
    /// The move is a read then a write through the store, which updates in place (SecItemUpdate
    /// carries the new class): there is no moment without the token, and a refused write leaves
    /// the old item as it was. A class that cannot be read is not guessed at. Nil when the listing
    /// itself failed (a locked keychain): nothing was tried, and the next launch tries again.
    public static func reclassTokens(in store: some TokenClassStore = KeychainStore.shared,
                                     prefix: String = refreshTokenPrefix) -> ReclassCounts? {
        guard let names = store.listAccounts(withPrefix: prefix) else { return nil }
        var moved = 0, already = 0, failed = 0
        for name in names {
            guard let stored = store.accessibleClass(name) else { failed += 1; continue }
            guard needsReclass(storedClass: stored, writeClass: store.writeClass) else { already += 1; continue }
            guard let value = store.get(name), store.set(value, account: name), store.get(name) == value,
                  store.accessibleClass(name) == store.writeClass else { failed += 1; continue }
            moved += 1
        }
        return ReclassCounts(moved: moved, already: already, failed: failed)
    }

    public enum MigrationResult: Equatable, Sendable {
        /// Copied to the shared keychain, read back equal, and the login copy deleted.
        case moved
        /// The shared keychain already holds the token (any equal login copy left by an
        /// interrupted move is deleted now).
        case alreadyShared
        /// Neither keychain holds a token for this account.
        case nothingToMove
        /// The shared keychain refused the write, read back something else, or lost the copy
        /// when the login copy was deleted; the token is in the login keychain and stays the one
        /// in use.
        case sharedUnavailable
        /// The login delete took the shared copy too and the login keychain refused the token
        /// back: it is in neither keychain, and the account must sign in again after this launch.
        case lost
    }

    /// Moves one account's token from the login keychain to the shared one.
    ///
    /// **The login copy is the founder's only copy of that sign-in**, so it is deleted only after
    /// the shared copy is written AND read back equal. Every other outcome leaves it in place.
    public static func migrateToShared(account: String) -> MigrationResult {
        let s = stores
        let existing = s.shared.get(account)
        guard let legacy = s.login.get(account) else {
            return existing == nil ? .nothingToMove : .alreadyShared
        }
        if let existing {
            // Both hold a token. Equal means a move was interrupted between write and delete;
            // the shared copy is proven, so the login copy can go. Different means neither can
            // be proven stale from here, so nothing is deleted (reads use the shared copy).
            if existing == legacy {
                switch deleteLoginCopy(of: legacy, account: account, stores: s) {
                case .sharedKept: break
                case .restoredToLogin: return .sharedUnavailable
                case .lost: return .lost
                }
            }
            return .alreadyShared
        }
        guard s.shared.set(legacy, account: account) else { return .sharedUnavailable }
        guard s.shared.get(account) == legacy else {
            // A shared copy that does not read back equal would shadow the good login copy on
            // every read, so it is removed and the login copy stays in use.
            s.shared.delete(account)
            return .sharedUnavailable
        }
        switch deleteLoginCopy(of: legacy, account: account, stores: s) {
        case .sharedKept: return .moved
        case .restoredToLogin: return .sharedUnavailable
        case .lost: return .lost
        }
    }
}

/// Holds nothing and refuses every write: the login keychain as the notification extension sees it.
struct NoSecretStore: SecretStore {
    func get(_ account: String) -> String? { nil }
    func set(_ value: String, account: String) -> Bool { false }
    func delete(_ account: String) {}
    func listAccounts(withPrefix prefix: String) -> [String]? { [] }
}

/// A value behind a lock, for static state shared across threads under Swift 6.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

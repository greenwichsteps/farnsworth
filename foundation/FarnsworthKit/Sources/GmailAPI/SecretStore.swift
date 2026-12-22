import Foundation
import Security

/// One place string secrets (refresh tokens) are kept, keyed by keychain account name.
///
/// Two real stores exist (`KeychainStore.login` and `KeychainStore.shared`); tests swap in an
/// in-memory one through `Keychain.stores`, so no test touches the real keychain.
public protocol SecretStore: Sendable {
    func get(_ account: String) -> String?
    /// True only when the value was stored. A shared keychain without its entitlement answers
    /// false (errSecMissingEntitlement), and the caller then keeps using the login keychain.
    @discardableResult func set(_ value: String, account: String) -> Bool
    func delete(_ account: String)
    /// The account names starting with `prefix`; nil when the READ FAILED (a locked
    /// data-protection keychain answers errSecInteractionNotAllowed), as opposed to `[]`, which
    /// means the query ran and found nothing.
    func listAccounts(withPrefix prefix: String) -> [String]?
    /// The names starting with `prefix` that can be read now, and whether that is all of them. A
    /// locked Mac cannot list a group holding an item written WhenUnlocked, yet can still read every
    /// item written after-first-unlock (live check, 2026-12-21); nil when even those cannot be read.
    func listReadable(withPrefix prefix: String) -> ReadableListing?
}

/// What `SecretStore.listReadable` found: `complete` is false when some items could not be listed.
public struct ReadableListing: Equatable, Sendable {
    public let names: [String]
    public let complete: Bool
    public init(names: [String], complete: Bool) {
        self.names = names
        self.complete = complete
    }
}

extension SecretStore {
    public func listReadable(withPrefix prefix: String) -> ReadableListing? {
        listAccounts(withPrefix: prefix).map { ReadableListing(names: $0, complete: true) }
    }

    /// `listAccounts` with a failed read counted as nothing, for callers that do not care why.
    public func accounts(withPrefix prefix: String) -> [String] { listAccounts(withPrefix: prefix) ?? [] }
}

/// A store whose items carry a lock class, so a launch can move items written under an older
/// class (`Keychain.reclassTokens`). Tests use an in-memory one.
public protocol TokenClassStore: SecretStore {
    /// The class a write through this store gives an item.
    var writeClass: String { get }
    /// The class `account`'s item is stored under; nil when it cannot be read.
    func accessibleClass(_ account: String) -> String?
}

/// A generic-password keychain store under the app's service name.
public struct KeychainStore: TokenClassStore {
    static let service = "com.greenwichsteps.farnsworth"

    /// The shared access group: the app and its notification extension both carry it, so the
    /// extension can read the tokens with the app closed (GRE-284 step 2). Since decision 3's second
    /// design (2026-12-21) it is a group only builds that check the signed queue are entitled to:
    /// every published build before 7 carries `retiredAccessGroup` instead, so one launched by a
    /// program that planted a row in the store finds no sign-in and cannot send it.
    public static let sharedAccessGroup = "T8FBT334MV.com.greenwichsteps.farnsworth.keys"

    /// The group builds through 6 kept everything in. Only the app is still entitled to it, and only
    /// to move items out of it once and then keep it empty (`Keychain.moveFromRetiredGroup`).
    public static let retiredAccessGroup = "T8FBT334MV.com.greenwichsteps.farnsworth.shared"

    /// Today's file-based login keychain, where every token lived before step 2. Its class stays
    /// WhenUnlocked: tokens are only ever moved OUT of it (`Keychain.migrateToShared`).
    public static let login = KeychainStore(accessGroup: nil, accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
    /// The data-protection keychain, in the shared access group, for refresh tokens: readable
    /// after the first unlock since boot, so the notification extension can read Gmail on a locked
    /// Mac and name sender and subject (founder, 2026-11-30, ruling R9; until then WhenUnlocked).
    /// Before the first unlock FileVault keeps them sealed. Tokens an older build wrote here
    /// WhenUnlocked move once at launch (`Keychain.reclassTokens`).
    public static let shared = KeychainStore(accessGroup: sharedAccessGroup,
                                             accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    /// The retired group, read and emptied by the move only. Same class as `shared`.
    public static let retired = KeychainStore(accessGroup: retiredAccessGroup,
                                              accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
    /// The NON-SECRET push values (refs, cursors, device id, heartbeat, paused, bannered): the same
    /// store as `shared`, same group and same class, since tokens moved to after-first-unlock too.
    /// Kept as its own name so a reader can tell push state from tokens at each call site.
    public static let sharedState = shared

    /// nil means the login keychain; a group means the data-protection keychain in that group.
    let accessGroup: String?
    /// The lock class a WRITE stores. A search never names one (see `base`), so an item written
    /// under the other class is still found, and moves to this class on its next write.
    /// (An immutable constant `kSecAttrAccessible…` CFString, so sharing it across threads is safe.)
    nonisolated(unsafe) let accessible: CFString

    /// `accessible` as the string an item's attributes report.
    public var writeClass: String { accessible as String }

    init(accessGroup: String?, accessible: CFString) {
        self.accessGroup = accessGroup
        self.accessible = accessible
    }

    func base(_ account: String? = nil) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
        ]
        if let account { q[kSecAttrAccount as String] = account }
        if let accessGroup {
            q[kSecUseDataProtectionKeychain as String] = true
            q[kSecAttrAccessGroup as String] = accessGroup
        } else {
            // Explicit false: without the key, a query on a signed build also reaches the
            // data-protection item, so a login-store delete removed the shared copy.
            q[kSecUseDataProtectionKeychain as String] = false
        }
        return q
    }

    public func get(_ account: String) -> String? {
        var query = base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    /// What a write stores: the value, on this device only (no iCloud Keychain sync), in this
    /// store's lock class.
    func updateAttributes(_ value: String) -> [String: Any] {
        [kSecValueData as String: Data(value.utf8),
         kSecAttrAccessible as String: accessible]
    }

    /// The shared data-protection group updates in place: access there is the entitlement's, and a
    /// delete-then-add left a moment with no item, which the notification extension read as an
    /// unknown push key or no cursor (final review, GRE-284 step 2). The login keychain keeps
    /// delete-then-add: its items carry the access list of whoever made them, so an update could
    /// write a token into an item another app planted and can read; a fresh add trusts this app
    /// alone (security review, 2026-11-29).
    var updatesInPlace: Bool { accessGroup != nil }

    @discardableResult
    public func set(_ value: String, account: String) -> Bool {
        let q = base(account)
        let attrs = updateAttributes(value)
        guard updatesInPlace else {
            SecItemDelete(q as CFDictionary)
            return SecItemAdd(q.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
        }
        let status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        return SecItemAdd(q.merging(attrs) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }

    /// The groups a delete reaches. The shared group's also reaches the retired one, so an item deleted
    /// while a keychain move is cut short (a scripting switch turned off, an account removed) cannot
    /// be copied back by the next launch's move (security review of 51a7d6ec, 1). Harmless after the
    /// move, which keeps the retired group empty; a build without that group deletes nothing there.
    var deleteGroups: [String?] {
        accessGroup == Self.sharedAccessGroup ? [accessGroup, Self.retiredAccessGroup] : [accessGroup]
    }

    public func delete(_ account: String) {
        for group in deleteGroups {
            SecItemDelete(KeychainStore(accessGroup: group, accessible: accessible).base(account) as CFDictionary)
        }
    }

    /// What one item's read says about the lock, for a caller that must tell "the keychain is
    /// sealed" from "no such token" (GRE-284 step 3). Reads the item's data, so before the first
    /// unlock since boot (or, for a token an older build wrote WhenUnlocked and launch has not yet
    /// moved, on any locked Mac) the read answers `errSecInteractionNotAllowed`.
    public enum Probe: Equatable, Sendable {
        case present, absent, locked, other
        /// The build has no entitlement for the keychain group (errSecMissingEntitlement): an outside,
        /// ad-hoc build. Permanent for this copy of the app, unlike `.other`.
        case missingEntitlement

        public static func classify(_ status: OSStatus) -> Probe {
            switch status {
            case errSecSuccess: return .present
            case errSecItemNotFound: return .absent
            case errSecInteractionNotAllowed: return .locked
            case errSecMissingEntitlement: return .missingEntitlement
            default: return .other
            }
        }
    }

    /// Reads `account`'s item once and reports only the status.
    public func probe(_ account: String) -> Probe {
        var query = base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        return Probe.classify(SecItemCopyMatching(query as CFDictionary, &out))
    }

    /// The lock class `account`'s item is stored under, read from its attributes (not its data);
    /// nil when there is no item or the read failed.
    public func accessibleClass(_ account: String) -> String? {
        var query = base(account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let attrs = out as? [String: Any] else { return nil }
        return attrs[kSecAttrAccessible as String] as? String
    }

    /// The whole group first; when a locked Mac refuses that search (an item written WhenUnlocked
    /// seals it, errSecInteractionNotAllowed), the after-first-unlock items alone, as incomplete.
    /// The login keychain has no classes to split by and answers as `listAccounts` does.
    public func listReadable(withPrefix prefix: String) -> ReadableListing? {
        if let all = listAccounts(withPrefix: prefix) { return ReadableListing(names: all, complete: true) }
        guard accessGroup != nil,
              let readable = listAccounts(withPrefix: prefix,
                                          accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly) else { return nil }
        return ReadableListing(names: readable, complete: false)
    }

    public func listAccounts(withPrefix prefix: String) -> [String]? {
        listAccounts(withPrefix: prefix, accessible: nil)
    }

    private func listAccounts(withPrefix prefix: String, accessible: CFString?) -> [String]? {
        var query = base()
        if let accessible { query[kSecAttrAccessible as String] = accessible }
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = out as? [[String: Any]] else { return nil }
        return items
            .compactMap { $0[kSecAttrAccount as String] as? String }
            .filter { $0.hasPrefix(prefix) }
            .sorted()
    }
}

import Foundation

/// Where `PushState` keeps its values. The same shape as GmailAPI's `SecretStore`, which this
/// package cannot see (FarnsworthUI depends on MailStore only); `app/Shared/PushAdapters.swift`
/// adapts the shared keychain to it for the app and the notification extension.
public protocol PushSecretStore: Sendable {
    func get(_ account: String) -> String?
    @discardableResult func set(_ value: String, account: String) -> Bool
    func delete(_ account: String)
    /// Nil when the READ FAILED (the data-protection keychain refuses reads before the first unlock
    /// since boot, and a listing fails whole on a locked Mac while any item in it is WhenUnlocked), as
    /// opposed to `[]`, which means nothing is stored.
    func listAccounts(withPrefix prefix: String) -> [String]?
}

extension PushSecretStore {
    public func accounts(withPrefix prefix: String) -> [String] { listAccounts(withPrefix: prefix) ?? [] }
}

/// What a push key resolves to. `unreadable` (a keychain sealed before the first unlock since boot)
/// is not `absent` (an account this Mac does not know): the first shows the placeholder, the second
/// nothing.
public enum PushRefLookup: Equatable, Sendable {
    case found(PushAccountRef)
    case absent
    case unreadable
}

/// One registered account as the notification extension sees it: which account a push key names,
/// where its refresh token lives (`legacyAccountID` picks the first account's old keychain name),
/// and whether only Inbox mail should banner.
public struct PushAccountRef: Codable, Equatable, Sendable {
    public let accountID: String
    public let legacyAccountID: String
    public let pushKey: String
    public let inboxOnly: Bool
    /// The category labels (`CATEGORY_PROMOTIONS`, ...) this account's Categorized Inbox splits out of
    /// the Inbox (review 5-notifications-relay #2), so "Inbox only" means the Inbox the app lists while
    /// it is closed too. Nil in a ref written before this existed: nothing split out.
    public let hiddenFromInbox: [String]?

    public init(accountID: String, legacyAccountID: String, pushKey: String, inboxOnly: Bool,
                hiddenFromInbox: [String]? = nil) {
        self.accountID = accountID; self.legacyAccountID = legacyAccountID
        self.pushKey = pushKey; self.inboxOnly = inboxOnly
        self.hiddenFromInbox = hiddenFromInbox
    }
}

/// One account's Gmail watch as last armed: when it lapses (epoch milliseconds, as Gmail answers) and the
/// label filter it was armed with, so the notification extension can renew the same watch while the app is
/// closed (founder, 2026-12-17). Without this a Mac closed for a week lost closed-app banners silently.
public struct PushWatch: Codable, Equatable, Sendable {
    public let expiresAt: Int64
    public let labelIds: [String]
    public init(expiresAt: Int64, labelIds: [String]) { self.expiresAt = expiresAt; self.labelIds = labelIds }
}

/// The small state the notification extension needs with the app quit (GRE-284 step 2), kept in
/// the shared keychain group beside the refresh tokens: each registered account's ref, each
/// account's history cursor, and this Mac's device id. The app's `PushRegistrar` writes it; the
/// extension reads the refs and moves the cursors.
///
/// Item names: `push_account_<accountID>` (the ref as JSON), `push_cursor_<accountID>`,
/// `push_device_id`, `push_keyindex` (R7), and step 3's `push_app_heartbeat`, `push_paused` and
/// `push_bannered_<accountID>`, `push_signin_shown_<accountID>` and `push_watch_<accountID>`, and `push_sound` and `push_last_banner`. None starts with `refresh_token_`, so none
/// can collide with a token.
public struct PushState: Sendable {
    static let refPrefix = "push_account_"
    static let cursorPrefix = "push_cursor_"
    static let deviceIdName = "push_device_id"
    /// Ruling R7: push key -> account id as a JSON object, an AfterFirstUnlock item read by `get`,
    /// so a locked Mac finds a ref without listing the group (the listing failed whole there while any
    /// item was WhenUnlocked, as tokens were until ruling R9).
    static let keyIndexName = "push_keyindex"
    static let heartbeatName = "push_app_heartbeat"
    static let pausedName = "push_paused"
    static let banneredPrefix = "push_bannered_"
    /// Present once the extension showed "New mail" for this account's expired sign-in (review
    /// 5-notifications-relay #3); `setRef` (the app registering again) and `removeRef` clear it.
    static let signInShownPrefix = "push_signin_shown_"
    static let fetchShownPrefix = "push_fetch_shown_"
    static let watchPrefix = "push_watch_"
    /// "New mail sound" as Settings has it: the sandboxed extension cannot read the app's defaults.
    static let soundName = "push_sound"
    /// When a new-mail banner last went out on this Mac, the app's or the extension's.
    static let lastBannerName = "push_last_banner"

    /// How long a heartbeat counts as "the app is running": the app writes one about every minute.
    public static let appRunningWindow: TimeInterval = 180
    /// Ruling R6: how long a heartbeat that is present but past `appRunningWindow` still counts as
    /// "the app is alive, asleep or napping" when the token cannot be read (before the first unlock
    /// since boot; it catches up after unlock).
    public static let appAliveWindow: TimeInterval = 12 * 60 * 60
    /// A heartbeat dated more than this far after `now` (the clock moved back) proves nothing.
    public static let futureSkew: TimeInterval = 60
    /// How many message ids per account `bannered` keeps (the newest).
    public static let banneredLimit = 50

    /// Step 1's UserDefaults keys, read only by `migrateFromDefaults`.
    static let legacyDeviceIdKey = "push.deviceId"
    static let legacyKeyPrefix = "push.key."

    private let store: any PushSecretStore

    public init(store: any PushSecretStore) {
        self.store = store
    }

    // MARK: refs

    public func ref(accountID: String) -> PushAccountRef? {
        decode(store.get(Self.refPrefix + accountID))
    }

    /// The ref whose push key is `pushKey`, or nil when none is found (unknown or unreadable).
    public func ref(pushKey: String) -> PushAccountRef? {
        if case .found(let ref) = lookup(pushKey: pushKey) { return ref }
        return nil
    }

    /// Like `ref(pushKey:)`, but a failed read (listing nil, or a listed item that will not read)
    /// is `.unreadable`, never `.absent`. A stored value that does not decode is skipped.
    public func lookup(pushKey: String) -> PushRefLookup {
        // The index first: two `get`s, readable on a locked Mac. Anything short of a ref that
        // decodes and carries this key (no index, no entry, missing or mismatched ref) falls
        // through to the listing, which alone may answer `.absent` or `.unreadable`.
        if let accountID = keyIndex()[pushKey], let ref = ref(accountID: accountID), ref.pushKey == pushKey {
            return .found(ref)
        }
        guard let names = store.listAccounts(withPrefix: Self.refPrefix) else { return .unreadable }
        var unreadable = false
        for name in names {
            guard let json = store.get(name) else { unreadable = true; continue }
            if let ref = decode(json), ref.pushKey == pushKey { return .found(ref) }
        }
        return unreadable ? .unreadable : .absent
    }

    @discardableResult
    public func setRef(_ ref: PushAccountRef) -> Bool {
        guard let data = try? JSONEncoder().encode(ref), let json = String(data: data, encoding: .utf8) else {
            return false
        }
        guard store.set(json, account: Self.refPrefix + ref.accountID) else { return false }
        store.delete(Self.signInShownPrefix + ref.accountID)
        store.delete(Self.fetchShownPrefix + ref.accountID)
        var index = keyIndex().filter { $0.value != ref.accountID }
        index[ref.pushKey] = ref.accountID
        writeKeyIndex(index)  // best effort: a lookup falls back to the listing without it
        return true
    }

    private func keyIndex() -> [String: String] {
        guard let json = store.get(Self.keyIndexName),
              let index = try? JSONDecoder().decode([String: String].self, from: Data(json.utf8)) else { return [:] }
        return index
    }

    private func writeKeyIndex(_ index: [String: String]) {
        guard let data = try? JSONEncoder().encode(index), let json = String(data: data, encoding: .utf8) else { return }
        store.set(json, account: Self.keyIndexName)
    }

    /// Forgets the account's ref and its cursor together: a cursor without a ref is never read.
    public func removeRef(accountID: String) {
        store.delete(Self.refPrefix + accountID)
        let index = keyIndex()
        let kept = index.filter { $0.value != accountID }
        if kept.count != index.count { writeKeyIndex(kept) }
        store.delete(Self.cursorPrefix + accountID)
        store.delete(Self.banneredPrefix + accountID)
        store.delete(Self.signInShownPrefix + accountID)
        store.delete(Self.fetchShownPrefix + accountID)
        store.delete(Self.watchPrefix + accountID)
    }

    // MARK: the watch

    /// The account's watch as last armed, by the app's registration or the extension's renewal.
    public func watch(accountID: String) -> PushWatch? {
        guard let json = store.get(Self.watchPrefix + accountID) else { return nil }
        return try? JSONDecoder().decode(PushWatch.self, from: Data(json.utf8))
    }

    public func setWatch(_ watch: PushWatch, accountID: String) {
        guard let data = try? JSONEncoder().encode(watch), let json = String(data: data, encoding: .utf8) else { return }
        store.set(json, account: Self.watchPrefix + accountID)
    }

    /// Whether the extension already showed "New mail" for this account's expired sign-in.
    public func signInShown(accountID: String) -> Bool {
        store.get(Self.signInShownPrefix + accountID) != nil
    }

    public func setSignInShown(accountID: String) {
        store.set("1", account: Self.signInShownPrefix + accountID)
    }

    /// Whether the extension already showed "New mail" because it could not read Gmail, and Gmail has not
    /// answered for this account since.
    public func fetchShown(accountID: String) -> Bool {
        store.get(Self.fetchShownPrefix + accountID) != nil
    }

    public func setFetchShown(_ shown: Bool, accountID: String) {
        if shown {
            store.set("1", account: Self.fetchShownPrefix + accountID)
        } else if fetchShown(accountID: accountID) {
            store.delete(Self.fetchShownPrefix + accountID)
        }
    }

    // MARK: cursors

    /// The history id the extension's next `history.list` starts from.
    public func cursor(accountID: String) -> String? {
        store.get(Self.cursorPrefix + accountID)
    }

    /// Moves the cursor FORWARD only: the app and the extension are separate processes that both
    /// write it, and a late writer with an older history id must not move it back. History ids are
    /// decimal strings, compared as numbers; a stored value that does not parse counts as absent.
    public func setCursor(_ historyId: String, accountID: String) {
        guard let new = UInt64(historyId) else { return }
        let name = Self.cursorPrefix + accountID
        if let stored = store.get(name).flatMap(UInt64.init), stored >= new { return }
        store.set(historyId, account: name)
    }

    // MARK: device id

    /// Made once per Mac, the first time anything asks. Nil when a new id cannot be stored and read
    /// back: an id that is not kept would be a new one on the next call, and each would leave the
    /// relay another row for this Mac. The caller must not mint over step 1's id still in defaults;
    /// `PushRegistrar` moves that one first.
    /// A failed read (a locked Mac) is nil too, never a new id: minting then would overwrite this
    /// Mac's id if the write got through.
    public func deviceId() -> String? {
        if let id = store.get(Self.deviceIdName) { return id }
        guard let names = store.listAccounts(withPrefix: Self.deviceIdName), !names.contains(Self.deviceIdName) else {
            return nil
        }
        let id = UUID().uuidString
        guard store.set(id, account: Self.deviceIdName), store.get(Self.deviceIdName) == id else { return nil }
        return id
    }

    // MARK: app heartbeat

    /// The app is running as of `date`. Stored as seconds since 1970, a decimal string.
    @discardableResult
    public func setAppRunning(at date: Date) -> Bool {
        store.set(String(Int64(date.timeIntervalSince1970)), account: Self.heartbeatName)
    }

    /// The app is quitting, so the extension should banner.
    public func clearAppRunning() {
        store.delete(Self.heartbeatName)
    }

    /// The last heartbeat, or nil when none is stored (cleared on quit or window close), it does not
    /// parse, or it cannot be read.
    public func heartbeat() -> Date? {
        store.get(Self.heartbeatName).flatMap(Int64.init).map { Date(timeIntervalSince1970: Double($0)) }
    }

    /// True when the last heartbeat is no more than `within` seconds before `now`, and no more than
    /// `futureSkew` after it. Missing, garbled or unreadable counts as not running (the extension
    /// then banners).
    public func appRunning(now: Date, within: TimeInterval) -> Bool {
        guard let beat = heartbeat() else { return false }
        return Self.beat(beat, isWithin: within, of: now)
    }

    /// Ruling R6: a heartbeat is PRESENT and at most `appAliveWindow` old (and not more than
    /// `futureSkew` ahead). Asked only when the token cannot be read (before the first unlock since
    /// boot): the app is then alive but napping.
    public func appAlive(now: Date) -> Bool {
        guard let beat = heartbeat() else { return false }
        return Self.beat(beat, isWithin: Self.appAliveWindow, of: now)
    }

    private static func beat(_ beat: Date, isWithin window: TimeInterval, of now: Date) -> Bool {
        let age = now.timeIntervalSince(beat)
        return age <= window && age >= -futureSkew
    }

    // MARK: sound

    /// The stored "New mail sound", mirrored by the app (`PushSoundMirror`).
    @discardableResult
    public func setNewMailSound(_ stored: String) -> Bool {
        store.set(stored, account: Self.soundName)
    }

    /// A new-mail banner just went out, sounding or not.
    public func setBannerPosted(at date: Date) {
        store.set(String(date.timeIntervalSince1970), account: Self.lastBannerName)
    }

    /// The sound for a banner the extension is about to show at `now`, which it also records: the chosen
    /// one, or none when a banner went out within `NewMailSound.quietBeforeChime`, so a burst chimes once
    /// (`PacedNotifications`' rule) and the extension does not chime again for mail the app just did.
    /// The lock covers two pushes answered at once in one extension process.
    public func claimSound(at now: Date) -> NewMailSound.Choice {
        Self.soundLock.withLock {
            let last = store.get(Self.lastBannerName).flatMap(Double.init)
            setBannerPosted(at: now)
            if let last, abs(now.timeIntervalSince1970 - last) < NewMailSound.quietBeforeChime { return .none }
            return NewMailSound.choice(store.get(Self.soundName))
        }
    }
    private static let soundLock = NSLock()

    // MARK: paused accounts

    /// The accounts whose banners are paused (a Focus filter), as a JSON array of account ids.
    @discardableResult
    public func setPaused(_ ids: Set<String>) -> Bool {
        guard let data = try? JSONEncoder().encode(ids.sorted()), let json = String(data: data, encoding: .utf8) else {
            return false
        }
        return store.set(json, account: Self.pausedName)
    }

    /// Empty when nothing is stored or the stored value does not decode.
    public func paused() -> Set<String> {
        Set(decodeIDs(store.get(Self.pausedName)))
    }

    // MARK: bannered message ids

    /// The message ids this account's pushes already put a banner up for, oldest first.
    public func bannered(accountID: String) -> [String] {
        decodeIDs(store.get(Self.banneredPrefix + accountID))
    }

    /// Adds ids not already kept, newest last, and keeps the newest `banneredLimit`.
    public func addBannered(_ ids: [String], accountID: String) {
        var kept = bannered(accountID: accountID)
        for id in ids where !kept.contains(id) { kept.append(id) }
        if kept.count > Self.banneredLimit { kept.removeFirst(kept.count - Self.banneredLimit) }
        guard let data = try? JSONEncoder().encode(kept), let json = String(data: data, encoding: .utf8) else { return }
        store.set(json, account: Self.banneredPrefix + accountID)
    }

    private func decodeIDs(_ json: String?) -> [String] {
        guard let json, let ids = try? JSONDecoder().decode([String].self, from: Data(json.utf8)) else { return [] }
        return ids
    }

    // MARK: step 1's values

    /// Moves step 1's `push.deviceId` and `push.key.<id>` from UserDefaults into this store, each
    /// removed from defaults only once the store holds it. Step 1's device id wins over one made
    /// since, because the relay's rows were made under it (a new id would leave the old row
    /// sending duplicate pushes). `inboxOnly` answers for a migrated account from its current
    /// notification setting. With nothing left in defaults it reads defaults once and writes nothing.
    public func migrateFromDefaults(_ defaults: UserDefaults, legacyAccountID: String,
                                    inboxOnly: (String) -> Bool) {
        if let id = defaults.string(forKey: Self.legacyDeviceIdKey) {
            if store.set(id, account: Self.deviceIdName), store.get(Self.deviceIdName) == id {
                defaults.removeObject(forKey: Self.legacyDeviceIdKey)
            }
        }
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(Self.legacyKeyPrefix) {
            let accountID = String(key.dropFirst(Self.legacyKeyPrefix.count))
            guard !accountID.isEmpty, let pushKey = value as? String else { continue }
            let ref = PushAccountRef(accountID: accountID, legacyAccountID: legacyAccountID,
                                     pushKey: pushKey, inboxOnly: inboxOnly(accountID))
            if setRef(ref), self.ref(accountID: accountID) == ref {
                defaults.removeObject(forKey: key)
            }
        }
    }

    private func decode(_ json: String?) -> PushAccountRef? {
        guard let json else { return nil }
        return try? JSONDecoder().decode(PushAccountRef.self, from: Data(json.utf8))
    }
}

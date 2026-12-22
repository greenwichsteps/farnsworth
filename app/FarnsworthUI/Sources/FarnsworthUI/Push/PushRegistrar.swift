import Foundation
import MailStore
import os

/// Registers this Mac's accounts with the push relay and arms each one's Gmail watch (GRE-284).
///
/// Per account, in order: skip when `push.enabled.<id>` is off (on unless set to off, since step 3), when the
/// account never granted the identity scopes, or when its `NotificationSetting` is `.none`. Otherwise
/// register (mode `all` for All Mail, else `inbox`), keep the relay's `pushKey` in the account's
/// `PushAccountRef`, ask Gmail to publish to the relay's topic with the relay's `labelIds`, and start
/// the notification extension's history cursor at the watch's history id. An account that was
/// registered and is now skipped is unregistered, and its watch stopped when the relay says no other
/// Mac still wants it.
///
/// Nothing here opens a browser or prompts: the ID token comes from a refresh, and an account without
/// the identity scopes is skipped before anything asks for one. Any failure (the relay's 429 or 503,
/// no network) leaves the stored state as it was, so the next refresh tries again.
///
/// State the extension reads (refs, cursors, the device id) lives in `PushState`, in the shared
/// keychain; UserDefaults keeps only the `push.enabled.<id>` switch, a setting (unset means on). The first refresh moves
/// step 1's `push.deviceId` and `push.key.<id>` out of defaults.
///
/// Logs (category `push`) carry no address, no full push key and no token of any kind.
public actor PushRegistrar {
    /// What a refresh needs to know about one account.
    public struct Account: Sendable, Equatable {
        public let id: String
        public let address: String
        public let grantedScopes: Set<String>
        /// Signed in through its owner's own Google client (`app/own-client-design.md`). The relay
        /// checks an ID token issued to OUR client, so such an account cannot register.
        public let usesOwnClient: Bool
        /// The category labels its Categorized Inbox splits out of the Inbox, for the extension's
        /// "Inbox only" rule (`PushAccountRef.hiddenFromInbox`; review 5-notifications-relay #2).
        public let hiddenFromInbox: [String]
        public init(id: String, address: String, grantedScopes: Set<String>, usesOwnClient: Bool = false,
                    hiddenFromInbox: [String] = []) {
            self.id = id; self.address = address; self.grantedScopes = grantedScopes
            self.usesOwnClient = usesOwnClient
            self.hiddenFromInbox = hiddenFromInbox
        }
    }

    /// The app's side of each account. Closures rather than a `GmailAPIClient` and a `GoogleOAuth`,
    /// because this package sees `MailStore` only; the app builds them over each account's own
    /// credentials.
    public struct Deps: Sendable {
        public var accounts: @Sendable () async -> [Account]
        public var setting: @Sendable (_ accountID: String) -> NotificationSetting
        /// A Google ID token for the account, from a silent refresh. Never interactive.
        public var idToken: @Sendable (_ accountID: String) async throws -> String
        /// `users.watch` on the account's mailbox. Answers the watch's `historyId` and when it lapses
        /// (epoch ms; nil when Gmail's answer has no number there).
        public var watch: @Sendable (_ accountID: String, _ topicName: String, _ labelIds: [String]) async throws
            -> (historyId: String, expiresAt: Int64?)
        /// `users.stop` on the account's mailbox.
        public var stopWatch: @Sendable (_ accountID: String) async throws -> Void
        /// This Mac's APNs token as hex. May never answer; `PushRegistrar` bounds the wait.
        public var apnsToken: @Sendable () async -> String
        public var environment: PushEnvironment
        /// The relay requires an entitlement for closed-app notifications and this Mac has none
        /// (`SubscriptionModel.blocksClosedNotifications`). False whenever the relay does not enforce, so a
        /// rollout changes nothing until it does.
        public var blockedByEntitlement: @Sendable () async -> Bool

        public init(accounts: @escaping @Sendable () async -> [Account],
                    setting: @escaping @Sendable (String) -> NotificationSetting,
                    idToken: @escaping @Sendable (String) async throws -> String,
                    watch: @escaping @Sendable (String, String, [String]) async throws -> (historyId: String, expiresAt: Int64?),
                    stopWatch: @escaping @Sendable (String) async throws -> Void,
                    apnsToken: @escaping @Sendable () async -> String,
                    environment: PushEnvironment,
                    blockedByEntitlement: @escaping @Sendable () async -> Bool = { false }) {
            self.accounts = accounts; self.setting = setting; self.idToken = idToken
            self.watch = watch; self.stopWatch = stopWatch; self.apnsToken = apnsToken
            self.environment = environment
            self.blockedByEntitlement = blockedByEntitlement
        }
    }

    public static let topicName = "projects/farnsworth-steps/topics/gmail-push"
    public static func enabledKey(_ accountID: String) -> String { "push.enabled.\(accountID)" }
    /// "Notify while closed" for one account: ON unless the stored switch says otherwise (founder,
    /// GRE-284 step 3). An unset key reads as on, so every reader goes through here, never `bool(forKey:)`.
    public static func isEnabled(_ accountID: String, defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey(accountID)) as? Bool ?? true
    }

    private static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "push")

    private let relay: PushRelayClient
    private let defaults: UserDefaults
    private let state: PushState
    private let legacyAccountID: String
    private let deps: Deps
    private let tokenTimeout: Duration

    /// Held by a refresh or a removal; never two at once.
    private var busy = false
    private var turnWaiters: [CheckedContinuation<Void, Never>] = []
    /// A refresh is waiting for the current one to end. Further calls fold into it.
    private(set) var isRefreshQueued = false
    /// The one wait on the APNs token source, and the runs waiting on it.
    private var tokenTask: Task<Void, Never>?
    /// For tests: the shared wait on the token source is still open (no answer yet).
    var isWaitingForToken: Bool { tokenTask != nil }
    private var tokenWaiters: [UUID: CheckedContinuation<String?, Never>] = [:]
    /// Step 1's defaults have been offered to `PushState` by this instance.
    private var migrated = false
    /// Accounts every refresh leaves alone: one moving to its personal Google Cloud project, from
    /// before it is unregistered until the move ends (`hold`).
    private var held: Set<String> = []

    /// `legacyAccountID` is `Account.migratedID`, written into each ref so the extension finds the
    /// first account's refresh token under its old keychain name.
    public init(relay: PushRelayClient, defaults: UserDefaults, state: PushState, legacyAccountID: String,
                deps: Deps, tokenTimeout: Duration = .seconds(30)) {
        self.relay = relay
        self.defaults = defaults
        self.state = state
        self.legacyAccountID = legacyAccountID
        self.deps = deps
        self.tokenTimeout = tokenTimeout
    }

    /// Brings every account's registration in line with its switches. Never throws. Called while one
    /// runs, it waits for that one and runs once more; any further calls meanwhile add nothing.
    public func refreshAll() async {
        if isRefreshQueued { return }
        isRefreshQueued = true
        await takeTurn()
        isRefreshQueued = false
        await runOnce()
        endTurn()
    }

    /// The account is being removed: unregister it while its credentials still exist, stop its watch
    /// when this Mac was the last, and forget its push keys. Its keys go even when the relay could
    /// not be reached, since nothing could retry for an account that is gone.
    /// Leaves the account out of every refresh until `release`. Moving an account to its personal
    /// Google Cloud project unregisters it first; without the hold, the refresh that removal sets off
    /// registered it again while Google's page was still open (live, 2026-12-08).
    public func hold(accountID: String) { held.insert(accountID) }
    public func release(accountID: String) { held.remove(accountID) }

    public func remove(accountID: String) async {
        await takeTurn()
        migrateOnce()
        if state.ref(accountID: accountID) != nil,
           let account = await deps.accounts().first(where: { $0.id == accountID }),
           AccountServices.grantsIdentity(account.grantedScopes) {
            await unregister(account)
        }
        state.removeRef(accountID: accountID)
        defaults.removeObject(forKey: Self.enabledKey(accountID))
        endTurn()
    }

    // MARK: one pass

    private func runOnce() async {
        migrateOnce()
        let blocked = await deps.blockedByEntitlement()
        var token: String??   // nil: not asked yet; .some(nil): asked and none came in time
        for account in await deps.accounts() {
            let id = account.id
            let registered = state.ref(accountID: id) != nil
            let setting = deps.setting(id)
            if held.contains(id) {
                Self.log.notice("push skip reason=held")
                continue
            }
            let reason: String? =
                !Self.isEnabled(id, defaults: defaults) ? "off"
                : blocked ? "noentitlement"
                : account.usesOwnClient ? "ownclient"
                : !AccountServices.grantsIdentity(account.grantedScopes) ? "scopes"
                : setting == .none ? "none" : nil
            if let reason {
                Self.log.notice("push skip reason=\(reason, privacy: .public)")
                // Without the identity scopes there is no ID token to unregister with, and asking
                // would reach Google's token endpoint on every refresh for nothing.
                // Nor for an account on its own client: its ID token would come from that client and the
                // relay would refuse it. Moving an account to its own client unregisters it first, while
                // it is still on ours (`AccountManaging.switchClient`).
                if registered, reason != "scopes", reason != "ownclient" { await unregister(account) }
                continue
            }
            if token == nil { token = .some(await apnsTokenInTime()) }
            guard let apns = token ?? nil else {
                Self.log.notice("push skip reason=notoken")
                continue
            }
            await register(account, mode: setting == .allMail ? .all : .inbox, apnsToken: apns)
        }
    }

    private func register(_ account: Account, mode: PushMode, apnsToken: String) async {
        guard let deviceId = deviceId() else { return }
        guard let idToken = await idToken(for: account) else { return }
        let reply: (pushKey: String, labelIds: [String])
        do {
            reply = try await relay.register(idToken: idToken, address: account.address, deviceId: deviceId,
                                             apnsToken: apnsToken, environment: deps.environment, mode: mode)
        } catch PushRelayError.refused(status: 402) {
            // The relay enforcing before this Mac knew: the same as `noentitlement`. No row was made, and the
            // next refresh (after the subscription model hears from the relay) decides again.
            Self.log.notice("push skip reason=noentitlement")
            return
        } catch {
            logError("register", error)
            return
        }
        let key = String(reply.pushKey.prefix(6))
        // Without a ref the extension cannot tell which account a push names, so a watch would only
        // wake it for nothing. The next refresh registers again and retries the write.
        guard state.setRef(PushAccountRef(accountID: account.id, legacyAccountID: legacyAccountID,
                                          pushKey: reply.pushKey, inboxOnly: mode == .inbox,
                                          hiddenFromInbox: account.hiddenFromInbox.isEmpty ? nil : account.hiddenFromInbox)) else {
            Self.log.error("push ref not stored k=\(key, privacy: .public)")
            return
        }
        let labels = reply.labelIds.isEmpty ? "all" : "inbox"
        Self.log.notice("push registered k=\(key, privacy: .public) labels=\(labels, privacy: .public)")
        let historyId: String
        do {
            let armed = try await deps.watch(account.id, Self.topicName, reply.labelIds)
            historyId = armed.historyId
            // What the extension needs to renew this watch while the app is closed (founder, 2026-12-17).
            if let expiresAt = armed.expiresAt {
                state.setWatch(PushWatch(expiresAt: expiresAt, labelIds: reply.labelIds), accountID: account.id)
            }
        } catch {
            // No cursor seeded: the extension seeds it from the first push instead.
            logError("watch", error)
            return
        }
        state.setCursor(historyId, accountID: account.id)
        Self.log.notice("push cursor seeded k=\(key, privacy: .public)")
    }

    private func unregister(_ account: Account) async {
        guard let deviceId = deviceId() else { return }
        guard let idToken = await idToken(for: account) else { return }
        let last: Bool
        do {
            last = try await relay.unregister(idToken: idToken, address: account.address, deviceId: deviceId)
        } catch {
            logError("unregister", error)
            return
        }
        state.removeRef(accountID: account.id)
        Self.log.notice("push unregistered last=\(last, privacy: .public)")
        guard last else { return }
        do {
            try await deps.stopWatch(account.id)
        } catch {
            logError("stop", error)
        }
    }

    private func idToken(for account: Account) async -> String? {
        do {
            return try await deps.idToken(account.id)
        } catch {
            logError("idtoken", error)
            return nil
        }
    }

    /// This Mac's id, kept in `PushState`, or nil (logged `nodevice`) when none can be kept. While
    /// step 1's id is still in defaults (its move failed), the move is retried and nothing new is
    /// made over it: the relay's rows were made under that id.
    private func deviceId() -> String? {
        if defaults.object(forKey: PushState.legacyDeviceIdKey) != nil {
            migrate()
            if defaults.object(forKey: PushState.legacyDeviceIdKey) != nil {
                Self.log.notice("push skip reason=nodevice")
                return nil
            }
        }
        guard let id = state.deviceId() else {
            Self.log.notice("push skip reason=nodevice")
            return nil
        }
        return id
    }

    /// Moves step 1's defaults into `PushState` at this instance's first refresh or removal. Later
    /// calls do nothing; `migrateFromDefaults` itself writes nothing once defaults hold none.
    private func migrateOnce() {
        guard !migrated else { return }
        migrated = true
        migrate()
    }

    private func migrate() {
        let setting = deps.setting
        state.migrateFromDefaults(defaults, legacyAccountID: legacyAccountID,
                                  inboxOnly: { setting($0) != .allMail })
    }

    /// The APNs token, or nil when none arrives within `tokenTimeout`. ONE wait on the token source
    /// is shared by every run: the source may ignore cancellation (as `PushToken.next()` does), so a
    /// run that gives up leaves that one wait in place for the next run instead of adding another.
    /// Each run waits on its own continuation here, which its timeout or the token resumes.
    private func apnsTokenInTime() async -> String? {
        if tokenTask == nil {
            let source = deps.apnsToken
            tokenTask = Task { [weak self] in
                let token = await source()
                await self?.tokenArrived(token)
            }
        }
        let id = UUID()
        let timeout = tokenTimeout
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            tokenWaiters[id] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.tokenTimedOut(id)
            }
        }
    }

    /// The shared wait answered. The next run asks the source again, which answers at once when the
    /// token is known and picks up a token macOS replaced.
    private func tokenArrived(_ token: String) {
        tokenTask = nil
        let waiting = tokenWaiters
        tokenWaiters = [:]
        for continuation in waiting.values { continuation.resume(returning: token) }
    }

    private func tokenTimedOut(_ id: UUID) {
        tokenWaiters.removeValue(forKey: id)?.resume(returning: nil)
    }

    // MARK: turns

    private func takeTurn() async {
        if busy {
            // `endTurn` hands the turn straight to the first waiter, so `busy` stays true.
            await withCheckedContinuation { turnWaiters.append($0) }
        } else {
            busy = true
        }
    }

    private func endTurn() {
        if turnWaiters.isEmpty {
            busy = false
        } else {
            turnWaiters.removeFirst().resume()
        }
    }

    // MARK: logging

    private func logError(_ stage: String, _ error: Error) {
        let kind = Self.kind(error)
        Self.log.error("push error stage=\(stage, privacy: .public) \(kind, privacy: .public)")
    }

    /// A short, fixed-shape name for an error: never its description, which can carry an address.
    static func kind(_ error: Error) -> String {
        switch error {
        case PushRelayError.refused(let status): return "refused-\(status)"
        case PushRelayError.malformedReply: return "malformed"
        case let error as URLError: return "url-\(error.code.rawValue)"
        default: return String(describing: type(of: error))
        }
    }
}

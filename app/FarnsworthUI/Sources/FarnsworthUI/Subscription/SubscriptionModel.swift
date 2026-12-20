import CryptoKit
import Foundation

/// Where the signed entitlement is kept. The app's live one is the shared data-protection keychain group,
/// item `subscription_entitlement`, readable after first unlock on this Mac only.
public protocol TokenStore: Sendable {
    func load() -> String?
    /// Nil deletes the item.
    func save(_ token: String?)
}

/// The subscription as the app sees it (subscription plan, Task 10): the entitlement the relay signed for this
/// Mac, what it allows, and the steps that get one (trial, sign-in by email link or code, Checkout).
///
/// The state is derived from the stored token at launch, before the network answers, and the relay's answer
/// replaces it. A token that does not verify for this Mac's device id is treated as none and never stored.
/// Nothing in the app stops working without an entitlement; it only decides closed-app notifications.
/// Nothing here logs a token, address, device id or handle.
@MainActor
@Observable
public final class SubscriptionModel {
    public enum SignInStep: Equatable {
        case idle
        case emailSent
        /// The subscription already has its Macs: pick one to remove (`removeMac`), which claims again.
        case tooManyMacs([MacEntry])
        /// The address has more than one subscription this Mac could use, or this Mac is on another: pick one
        /// (`chooseSubscription`), which claims again.
        case chooseSubscription([SubscriptionOption])
        case failed(String)

        /// A prompt the person is answering for a claim already made (pick a Mac, pick a subscription).
        var isPrompt: Bool {
            switch self {
            case .tooManyMacs, .chooseSubscription: true
            case .idle, .emailSent, .failed: false
            }
        }
    }

    static let trialUsedKey = "subscription.trialUsed"
    static let requiredKey = "subscription.required"
    static let offeredKey = "subscription.offered"
    static let paidThroughKey = "subscription.paidThrough"

    public private(set) var macs: [MacEntry] = []
    public var signInStep: SignInStep = .idle
    private(set) var entitlement: Entitlement?
    /// When the paid subscription is paid through, as the relay last said (`EntitlementReply.paidThrough`); nil
    /// for a trial, comp, none, or a relay too old to send it. Kept beside the entitlement and across launches
    /// (in defaults: a date, nothing that identifies anyone), so the pane names the right day before the first
    /// refresh. A refresh that cannot reach the relay keeps it, as it keeps the token.
    public private(set) var paidThrough: Date?
    private(set) var trialUsed: Bool
    /// What the relay last said about enforcing entitlements for closed-app notifications. Kept across launches so
    /// the first push refresh after a launch already knows; false until the relay says otherwise.
    public private(set) var requiresEntitlement: Bool
    /// What the relay last said about offering the subscription (`OFFER_SUBSCRIPTION`). Kept across launches;
    /// false until the relay says otherwise, so nothing is sold that the server did not offer.
    public private(set) var offered: Bool
    /// Whether the relay has ever answered on this Mac (kept as `offered` is): until it has, `offered` is only the
    /// safe default, and the copy says only what is true either way (founder, 2026-12-12).
    private(set) var offerKnown: Bool
    /// `offered` as the copy needs it.
    var offer: SubscriptionOffer { !offerKnown ? .unknown : offered ? .onSale : .closedBeta }
    /// How often the screens that show the offer ask again while the relay has never answered.
    static let unansweredRetry: TimeInterval = 30
    /// True after a refresh that could not reach the relay, until one that did: the 7-day grace applies only then.
    private(set) var lastRefreshFailed = false
    /// True after a trial start or a Mac removal that could not be sent or reached the relay (unreachable or 5xx),
    /// until the next one that did. A refusal is an answer, not this: retrying cannot help, so it refreshes
    /// instead. The Subscription pane says so under its buttons.
    public private(set) var lastActionFailed = false
    /// "This Mac already has a subscription." after Subscribe was refused for that reason (409
    /// already_subscribed), until the next Subscribe.
    public private(set) var subscribeNotice: String?

    /// What the last claim was, so a remove after `too_many_macs` can claim again with the same proof.
    private enum Claim {
        case link(String)
        case code(String)
        case checkout(String)
    }
    @ObservationIgnored private var pendingClaim: Claim?
    /// The subscription picked from `chooseSubscription`, sent again with a Remove after `too_many_macs`.
    @ObservationIgnored private var pendingChoice: String?
    /// Bumped by `cancelSignIn`: a claim answers only if no Cancel came while it was in flight, so a late 409
    /// cannot bring a prompt back and a late refusal cannot show a failure after the person dismissed it.
    @ObservationIgnored private var signInGeneration = 0

    /// Relay calls overlap (a cold launch from the sign-in email sends the launch refresh and the link's claim
    /// together), and answers can land in any order. Each call takes the next number when it starts; an answer
    /// older than the last one applied is dropped, so a late `none` cannot undo a newer claim or trial.
    @ObservationIgnored private var lastIssued = 0
    @ObservationIgnored private var lastApplied = 0
    /// Read from the Keychain once, then kept: it never changes while the app runs.
    @ObservationIgnored private var cachedDeviceId: String?

    @ObservationIgnored private let client: EntitlementClient
    @ObservationIgnored private let store: any TokenStore
    @ObservationIgnored private let readDeviceId: () -> String?
    @ObservationIgnored private let model: String
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let publicKey: Curve25519.Signing.PublicKey
    /// Waits the given seconds (a test's clock replaces it). Used for the refresh at `through`.
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void
    /// The refresh scheduled for when the current entitlement's `through` passes.
    @ObservationIgnored private var throughRefresh: Task<Void, Never>?
    /// Where a handled link sends Settings, so its outcome is on screen even when Settings was closed.
    @ObservationIgnored private let navigation: SettingsNavigation

    public convenience init(client: EntitlementClient, store: any TokenStore, deviceId: @escaping () -> String?,
                            model: String, now: @escaping () -> Date = Date.init, defaults: UserDefaults = .standard) {
        self.init(client: client, store: store, deviceId: deviceId, model: model, now: now, defaults: defaults,
                  publicKey: .farnsworth)
    }

    init(client: EntitlementClient, store: any TokenStore, deviceId: @escaping () -> String?, model: String,
         now: @escaping () -> Date, defaults: UserDefaults, publicKey: Curve25519.Signing.PublicKey,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
         navigation: SettingsNavigation = .shared) {
        self.client = client
        self.store = store
        self.readDeviceId = deviceId
        self.model = model
        self.now = now
        self.defaults = defaults
        self.publicKey = publicKey
        self.sleep = sleep
        self.navigation = navigation
        trialUsed = defaults.bool(forKey: Self.trialUsedKey)
        requiresEntitlement = defaults.bool(forKey: Self.requiredKey)
        offered = defaults.bool(forKey: Self.offeredKey)
        offerKnown = defaults.object(forKey: Self.offeredKey) != nil
        entitlement = storedEntitlement()
        paidThrough = (defaults.object(forKey: Self.paidThroughKey) as? Double).map(Date.init(timeIntervalSince1970:))
    }

    // MARK: State

    var state: SubscriptionState {
        .current(entitlement: entitlement, trialUsed: trialUsed, now: now(), lastRefreshFailed: lastRefreshFailed)
    }

    public var isEntitled: Bool {
        switch state {
        case .trial, .subscribed: true
        case .none: false
        }
    }

    /// Closed-app notifications are off for this Mac: the relay requires an entitlement and there is none. The one
    /// place that rule lives; the push registrar and the Settings switch both ask it.
    public var blocksClosedNotifications: Bool { requiresEntitlement && !isEntitled }

    /// This Mac's handle, to mark "This Mac" in `macs`. Nil while the device id cannot be read.
    public var thisMacHandle: String? {
        deviceId().map(MacEntry.handle(forDeviceId:))
    }

    // MARK: Relay calls

    /// Asks the relay for the current entitlement. A failure keeps the stored one and starts the offline grace.
    /// A refusal (4xx) is an answer, not an unreachable relay: it keeps the token but starts no grace.
    public func refresh() async {
        guard let id = deviceId() else { return }
        let sequence = issue()
        do {
            apply(try await client.refresh(deviceId: id, model: model), deviceId: id, sequence: sequence)
        } catch {
            guard sequence > lastApplied else { return }
            // The keychain may have been locked when the model was built: read the stored token again.
            if entitlement == nil {
                entitlement = storedEntitlement()
                scheduleThroughRefresh()
            }
            if Self.isUnreachable(error) {
                lastApplied = sequence
                lastRefreshFailed = true
            }
        }
    }

    /// For the welcome screen's two ways, the Add Account sheet's and Settings > Subscription, for as long as one
    /// shows: while the relay has never answered (a first launch offline), ask every 30 seconds, so the right copy
    /// appears soon after the Mac gets online rather than at the next daily refresh or launch. Asks nothing once it
    /// has answered, on this launch or an earlier one; ends when the screen closes (the task is cancelled).
    func refreshUntilAnswered() async {
        while !offerKnown, !Task.isCancelled {
            await refresh()
            guard !offerKnown, !Task.isCancelled else { return }
            do { try await sleep(Self.unansweredRetry) } catch { return }
        }
    }

    private static func isUnreachable(_ error: any Error) -> Bool {
        switch error as? EntitlementClientError {
        case .refused(let status, _): status >= 500
        case .tooManyMacs, .chooseSubscription, .malformedReply: false
        case nil: true
        }
    }

    /// Starts the 14-day trial. A refusal (a trial already used) changes nothing; a refresh tells the truth.
    public func startTrial() async {
        guard let id = deviceId() else { return lastActionFailed = true }
        let sequence = issue()
        do {
            apply(try await client.startTrial(deviceId: id, model: model), deviceId: id, sequence: sequence)
            lastActionFailed = false
        } catch {
            await failed(error)
        }
    }

    /// Asks the relay to email a sign-in link and code. It answers the same whatever the address is, so a
    /// refusal still reads as sent; only an unreachable relay fails.
    public func requestSignIn(email: String) async {
        guard let id = deviceId() else { return signInStep = .failed(Copy.unavailable) }
        do {
            try await client.requestLink(deviceId: id, email: email.trimmingCharacters(in: .whitespacesAndNewlines))
            signInStep = .emailSent
        } catch is EntitlementClientError {
            signInStep = .emailSent
        } catch {
            signInStep = .failed(Copy.unreachable)
        }
    }

    /// Redeems the 8-digit code from the sign-in email.
    public func enterCode(_ code: String) async {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.count == 8, code.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return signInStep = .failed(Copy.badCode)
        }
        await claim(.code(code), remove: nil, choose: nil)
    }

    /// Removes another Mac by handle: from the `too_many_macs` list it claims again with the same proof;
    /// otherwise it removes it from this Mac's subscription.
    public func removeMac(_ handle: String) async {
        if case .tooManyMacs = signInStep, let pending = pendingClaim {
            return await claim(pending, remove: handle, choose: pendingChoice)
        }
        guard let id = deviceId() else { return lastActionFailed = true }
        let sequence = issue()
        do {
            apply(try await client.removeMac(deviceId: id, remove: handle), deviceId: id, sequence: sequence)
            lastActionFailed = false
        } catch {
            await failed(error)
        }
    }

    /// Cancel in the sign-in section: back to where the pane started, with nothing pending, so a later Remove
    /// is a plain Mac removal and a later link is claimed. A request already sent is not called back.
    public func cancelSignIn() {
        signInGeneration += 1
        pendingClaim = nil
        pendingChoice = nil
        signInStep = .idle
    }

    /// Picks a subscription from the `chooseSubscription` options (by handle) and claims again with the same
    /// proof. Does nothing unless that prompt is up with a claim pending.
    public func chooseSubscription(_ handle: String) async {
        guard case .chooseSubscription = signInStep, let pending = pendingClaim else { return }
        await claim(pending, remove: nil, choose: handle)
    }

    /// An action that threw: unreachable says so; anything else was an answer, so show what the relay says now.
    private func failed(_ error: any Error) async {
        if Self.isUnreachable(error) {
            lastActionFailed = true
        } else {
            lastActionFailed = false
            await refresh()
        }
    }

    /// Stripe Checkout's page for this Mac, to open in the browser. Nil unless https. When the relay says this Mac
    /// is subscribed already (409 already_subscribed), says so in `subscribeNotice` and refreshes to show it.
    public func subscribeURL() async -> URL? {
        subscribeNotice = nil
        guard let id = deviceId() else { return nil }
        do {
            return Self.https(try await client.checkoutURL(deviceId: id))
        } catch let EntitlementClientError.refused(status, kind) where status == 409 && kind == "already_subscribed" {
            subscribeNotice = Copy.alreadySubscribed
            await refresh()
            return nil
        } catch let EntitlementClientError.refused(status, kind) where status == 403 && kind == "not_offered" {
            // The relay stopped offering the subscription after this screen was drawn: a refresh brings `offered`
            // back false, which hides Subscribe. Nothing failed.
            await refresh()
            return nil
        } catch {
            return nil
        }
    }

    /// Stripe's billing portal for this Mac's subscription, to open in the browser. Nil unless https.
    public func manageURL() async -> URL? {
        guard let id = deviceId() else { return nil }
        return Self.https(try? await client.portalURL(deviceId: id))
    }

    // MARK: Links back into the app

    /// `farnsworth://signin?t=<token>` (the sign-in email's link) and `farnsworth://checkout?session=<id>`
    /// (Stripe's return page) claim, and answer true. Anything else, `mailto:` included, answers false and
    /// does nothing. The values are checked against the relay's own formats before anything is sent.
    public func open(_ url: URL) async -> Bool {
        guard url.scheme?.lowercased() == "farnsworth",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.path.isEmpty,
              let items = parts.queryItems, items.count == 1, let value = items[0].value
        else { return false }
        let proof: Claim
        switch (parts.host?.lowercased(), items[0].name) {
        case ("signin", "t") where Self.matches(value, Self.linkToken):
            proof = .link(value)
        case ("checkout", "session") where Self.matches(value, Self.checkoutSession):
            proof = .checkout(value)
        default:
            return false
        }
        // What the link leads to (subscribed, a fourth Mac, a link already used) shows on the Subscription tab,
        // which may be closed or showing another tab.
        navigation.showSubscription()
        // Any web page can open a well-formed link. While the person is picking a Mac to remove or a
        // subscription, one must not replace the claim they are finishing: it is ours, so it is handled, by
        // doing nothing.
        if signInStep.isPrompt { return true }
        await claim(proof, remove: nil, choose: nil)
        return true
    }

    // MARK: Plumbing

    /// The relay's formats: a link token is 32 random bytes as base64url (43 characters); a Checkout session
    /// id is Stripe's `cs_` id.
    private static let linkToken = /^[A-Za-z0-9_-]{43}$/
    private static let checkoutSession = /^cs_[A-Za-z0-9_]{1,200}$/

    private static func matches(_ value: String, _ regex: Regex<Substring>) -> Bool {
        value.wholeMatch(of: regex) != nil
    }

    private static func https(_ url: URL?) -> URL? {
        guard let url, url.scheme?.lowercased() == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    /// `choose` is the subscription picked from a `choose_subscription` prompt (sign-in only; Checkout's claim
    /// names its own subscription), kept so a Remove after `too_many_macs` sends it again.
    private func claim(_ claim: Claim, remove: String?, choose: String?) async {
        guard let id = deviceId() else { return signInStep = .failed(Copy.unavailable) }
        let sequence = issue()
        let generation = signInGeneration
        let result: Result<EntitlementReply, any Error>
        do {
            switch claim {
            case .link(let token):
                result = .success(try await client.claim(deviceId: id, model: model, token: token, code: nil,
                                                         remove: remove, choose: choose))
            case .code(let code):
                result = .success(try await client.claim(deviceId: id, model: model, token: nil, code: code,
                                                         remove: remove, choose: choose))
            case .checkout(let session):
                result = .success(try await client.claimCheckout(deviceId: id, model: model, session: session,
                                                                 remove: remove))
            }
        } catch {
            result = .failure(error)
        }
        // Cancelled while in flight: the answer changes nothing on screen. A success still linked this Mac at
        // the relay, so ask what holds now rather than leave the state behind it.
        guard generation == signInGeneration else {
            if case .success = result { await refresh() }
            return
        }
        do {
            let reply = try result.get()
            let applied = apply(reply, deviceId: id, sequence: sequence)
            pendingClaim = nil
            pendingChoice = nil
            signInStep = .idle
            // A refresh issued after this claim answered first (from before the claim landed) and this reply was
            // dropped as stale. The claim consumed its link, code or session, so ask the relay what holds now.
            if !applied { await refresh() }
        } catch EntitlementClientError.tooManyMacs(let list) {
            pendingClaim = claim
            pendingChoice = choose
            signInStep = .tooManyMacs(list)
        } catch EntitlementClientError.chooseSubscription(let options) where !options.isEmpty {
            pendingClaim = claim
            pendingChoice = nil
            signInStep = .chooseSubscription(options)
        } catch EntitlementClientError.chooseSubscription {
            // Nothing to pick from: the relay gave the request back, but there is no answer to send.
            pendingClaim = nil
            pendingChoice = nil
            signInStep = .failed(Copy.refused(nil))
        } catch let EntitlementClientError.refused(_, kind) {
            pendingClaim = nil
            pendingChoice = nil
            signInStep = .failed(Copy.refused(kind))
        } catch {
            signInStep = .failed(Copy.unreachable)
        }
    }

    private func issue() -> Int {
        lastIssued += 1
        return lastIssued
    }

    private func deviceId() -> String? {
        if let cachedDeviceId { return cachedDeviceId }
        cachedDeviceId = readDeviceId()
        return cachedDeviceId
    }

    /// Applies a reply unless a newer one (by when its call started) was applied already; false when dropped.
    @discardableResult
    private func apply(_ reply: EntitlementReply, deviceId: String, sequence: Int) -> Bool {
        guard sequence > lastApplied else { return false }
        lastApplied = sequence
        lastRefreshFailed = false
        trialUsed = reply.trialUsed
        defaults.set(reply.trialUsed, forKey: Self.trialUsedKey)
        requiresEntitlement = reply.required
        defaults.set(reply.required, forKey: Self.requiredKey)
        offered = reply.offer
        offerKnown = true
        defaults.set(reply.offer, forKey: Self.offeredKey)
        macs = reply.macs
        if let token = reply.token, let verified = Entitlement.verify(token, deviceId: deviceId, publicKey: publicKey) {
            entitlement = verified
            store.save(token)
            setPaidThrough(verified.kind == .subscription ? reply.paidThrough : nil)
        } else {
            // None, or a token that is not this Mac's (or not the relay's): either way there is no entitlement.
            entitlement = nil
            store.save(nil)
            setPaidThrough(nil)
        }
        scheduleThroughRefresh()
        return true
    }

    private func setPaidThrough(_ date: Date?) {
        paidThrough = date
        if let date {
            defaults.set(date.timeIntervalSince1970, forKey: Self.paidThroughKey)
        } else {
            defaults.removeObject(forKey: Self.paidThroughKey)
        }
    }

    /// Refreshes once the current entitlement's `through` passes (a second after), so one that runs out while
    /// the app runs is renewed or dropped then, not at the next daily tick. Replaces any earlier schedule. A
    /// `through` already past schedules nothing: the relay's clock may lag this Mac's, and asking again at once
    /// could repeat without end; the daily tick asks instead.
    private func scheduleThroughRefresh() {
        throughRefresh?.cancel()
        throughRefresh = nil
        guard let through = entitlement?.through else { return }
        let wait = through.timeIntervalSince(now())
        guard wait > 0 else { return }
        let sleep = self.sleep
        throughRefresh = Task { [weak self] in
            do { try await sleep(wait + 1) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.refresh()
        }
    }

    private func storedEntitlement() -> Entitlement? {
        guard let token = store.load(), let id = deviceId() else { return nil }
        return Entitlement.verify(token, deviceId: id, publicKey: publicKey)
    }

    private enum Copy {
        static let unavailable = "This Mac's identity could not be read. Unlock the Mac and try again."
        static let unreachable = "Could not reach Farnsworth. Check the connection and try again."
        static let badCode = "Enter the 8-digit code from the email."
        static let alreadySubscribed = "This Mac already has a subscription."

        static func refused(_ kind: String?) -> String {
            switch kind {
            case "used", "expired", "invalid":
                "That link or code is no longer valid. Ask for a new email."
            case "not_complete":
                "The payment is not complete yet. Try again in a moment."
            default:
                "Could not sign in. Try again."
            }
        }
    }
}

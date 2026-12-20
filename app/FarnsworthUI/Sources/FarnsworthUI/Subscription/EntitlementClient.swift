import CryptoKit
import Foundation

/// One Mac on a subscription, as the relay lists it. `id` is the Mac's HANDLE, never its device id
/// (a device id is a Mac's only credential with the relay).
public struct MacEntry: Equatable, Sendable {
    public let id: String
    public let model: String
    public let lastSeen: Date

    public init(id: String, model: String, lastSeen: Date) {
        self.id = id
        self.model = model
        self.lastSeen = lastSeen
    }

    /// The relay's handle for a device id: the first 32 lowercase hex characters of its SHA-256.
    /// The app computes its own to mark "This Mac" in the list.
    public static func handle(forDeviceId deviceId: String) -> String {
        let digest = SHA256.hash(data: Data(deviceId.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(32))
    }
}

/// One subscription a sign-in could put this Mac on, as the relay offers it in 409 `choose_subscription`. `id` is
/// the subscription's HANDLE, never a subscriber id; `macs` are the model names of the Macs on it.
public struct SubscriptionOption: Equatable, Sendable {
    public let id: String
    /// When it is paid through; the comp sentinel (2100-01-01) for a free one.
    public let through: Date
    /// A free (comp) subscription.
    public let comp: Bool
    public let macs: [String]
    /// The subscription this Mac is on now.
    public let current: Bool

    public init(id: String, through: Date, comp: Bool, macs: [String], current: Bool) {
        self.id = id
        self.through = through
        self.comp = comp
        self.macs = macs
        self.current = current
    }
}

/// The relay's refresh-shaped reply (refresh, trial, claim, macs/remove, checkout/claim).
public struct EntitlementReply: Equatable, Sendable {
    public let state: String
    public let token: String?
    public let trialUsed: Bool
    public let macs: [MacEntry]
    /// The relay enforces entitlements for closed-app notifications (its `REQUIRE_ENTITLEMENT`). Absent from an
    /// older relay's reply, which reads as not enforcing, so the app keeps every notification until it says so.
    public let required: Bool
    /// The relay is offering the subscription (its `OFFER_SUBSCRIPTION`: trial and Checkout). Absent from an older
    /// relay's reply, which reads as not offering: the app never shows payment the server did not offer.
    public let offer: Bool
    /// When a PAID subscription is paid through: the token's `through` less the relay's 3-day renewal grace, so
    /// "Subscribed through" names the day the person paid for. Only a paid subscription carries it (trial, comp
    /// and none do not), and an older relay sends none; the pane then shows the token's `through`.
    public let paidThrough: Date?

    public init(state: String, token: String?, trialUsed: Bool, macs: [MacEntry], required: Bool = false,
                offer: Bool = false, paidThrough: Date? = nil) {
        self.state = state
        self.token = token
        self.trialUsed = trialUsed
        self.macs = macs
        self.required = required
        self.offer = offer
        self.paidThrough = paidThrough
    }
}

public enum EntitlementClientError: Error, Equatable {
    /// The relay answered something other than 200; `kind` is the body's `error` string when it had one
    /// (`invalid`, `used`, `expired`, `already_subscribed`, `not_complete`, `no_entitlement`, `forbidden`...).
    case refused(status: Int, kind: String?)
    /// 409 `too_many_macs`: the subscription already has its Macs; the list says which can be removed.
    case tooManyMacs([MacEntry])
    /// 409 `choose_subscription`: the address has more than one subscription this Mac could use (or this Mac is
    /// on another one); the person picks one and the claim is sent again with `choose`.
    case chooseSubscription([SubscriptionOption])
    /// A 200 whose body lacks the expected fields.
    case malformedReply
}

/// The relay's entitlement endpoints (subscription plan, Task 9). Wire formats: `relay/src/entitlements.ts`,
/// `signin.ts`, `macs.ts`, `checkout.ts`. Nothing here logs an address, email, device id, token or code.
public struct EntitlementClient: Sendable {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let base: URL
    private let transport: Transport

    public init(
        base: URL = URL(string: "https://push.farnsworthsteps.com")!,
        transport: @escaping Transport = { try await URLSession.shared.data(for: $0) }
    ) {
        self.base = base
        self.transport = transport
    }

    public func refresh(deviceId: String, model: String) async throws -> EntitlementReply {
        try reply(await post("refresh", ["deviceId": deviceId, "model": model]))
    }

    public func startTrial(deviceId: String, model: String) async throws -> EntitlementReply {
        try reply(await post("trial", ["deviceId": deviceId, "model": model]))
    }

    /// Asks the relay to email a sign-in link and code. It answers the same whatever the address is.
    public func requestLink(deviceId: String, email: String) async throws {
        _ = try await post("link", ["deviceId": deviceId, "email": email])
    }

    /// Redeems a sign-in link token or an 8-digit code (the caller supplies one), optionally on the subscription
    /// the person chose (`choose`, a handle from `chooseSubscription`) and removing another Mac by handle first.
    public func claim(deviceId: String, model: String, token: String?, code: String?,
                      remove: String?, choose: String? = nil) async throws -> EntitlementReply {
        var body = ["deviceId": deviceId, "model": model]
        if let token { body["token"] = token }
        if let code { body["code"] = code }
        if let remove { body["remove"] = remove }
        if let choose { body["choose"] = choose }
        return try reply(await post("claim", body))
    }

    public func removeMac(deviceId: String, remove: String) async throws -> EntitlementReply {
        try reply(await post("macs/remove", ["deviceId": deviceId, "remove": remove]))
    }

    public func checkoutURL(deviceId: String) async throws -> URL {
        try url(await post("checkout", ["deviceId": deviceId]))
    }

    /// Links this Mac to a completed Checkout session's subscription, optionally removing another Mac by handle
    /// first (the relay answers 409 `too_many_macs` here as `claim` does).
    public func claimCheckout(deviceId: String, model: String, session: String,
                              remove: String? = nil) async throws -> EntitlementReply {
        var body = ["deviceId": deviceId, "model": model, "session": session]
        if let remove { body["remove"] = remove }
        return try reply(await post("checkout/claim", body))
    }

    public func portalURL(deviceId: String) async throws -> URL {
        try url(await post("portal", ["deviceId": deviceId]))
    }

    // MARK: Plumbing

    private func post(_ path: String, _ body: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: base.appendingPathComponent("entitlement/" + path))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw EntitlementClientError.malformedReply }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard http.statusCode == 200 else {
            if http.statusCode == 409, object?["error"] as? String == "too_many_macs" {
                throw EntitlementClientError.tooManyMacs(Self.macs(object?["macs"]))
            }
            if http.statusCode == 409, object?["error"] as? String == "choose_subscription" {
                throw EntitlementClientError.chooseSubscription(Self.subscriptions(object?["subscriptions"]))
            }
            throw EntitlementClientError.refused(status: http.statusCode, kind: object?["error"] as? String)
        }
        guard let object else { throw EntitlementClientError.malformedReply }
        return object
    }

    private func reply(_ object: [String: Any]) throws -> EntitlementReply {
        guard let state = object["state"] as? String else { throw EntitlementClientError.malformedReply }
        return EntitlementReply(state: state, token: object["entitlement"] as? String,
                                trialUsed: object["trialUsed"] as? Bool ?? false,
                                macs: Self.macs(object["macs"]), required: object["required"] as? Bool ?? false,
                                offer: object["offer"] as? Bool ?? false,
                                paidThrough: (object["paidThrough"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) })
    }

    private func url(_ object: [String: Any]) throws -> URL {
        guard let string = object["url"] as? String, let url = URL(string: string) else {
            throw EntitlementClientError.malformedReply
        }
        return url
    }

    private static func subscriptions(_ value: Any?) -> [SubscriptionOption] {
        (value as? [[String: Any]] ?? []).compactMap { item in
            guard let id = item["id"] as? String, let ms = item["through"] as? Double else { return nil }
            return SubscriptionOption(id: id, through: Date(timeIntervalSince1970: ms / 1000),
                                      comp: item["comp"] as? Bool ?? false,
                                      macs: item["macs"] as? [String] ?? [],
                                      current: item["current"] as? Bool ?? false)
        }
    }

    private static func macs(_ value: Any?) -> [MacEntry] {
        (value as? [[String: Any]] ?? []).compactMap { item in
            guard let id = item["id"] as? String, let model = item["model"] as? String,
                  let ms = item["lastSeen"] as? Double else { return nil }
            return MacEntry(id: id, model: model, lastSeen: Date(timeIntervalSince1970: ms / 1000))
        }
    }
}

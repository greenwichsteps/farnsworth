import Foundation

/// Which Apple push service this build's token belongs to (GRE-284).
public enum PushEnvironment: String, Sendable {
    case development, production
}

/// What a registration asks the relay to wake this Mac for: INBOX mail only, or all mail.
public enum PushMode: String, Sendable {
    case inbox, all
}

public enum PushRelayError: Error, Equatable {
    /// The relay answered something other than 200 (401, 403, 429, 503 and the rest).
    case refused(status: Int)
    /// A 200 whose body lacks the expected fields.
    case malformedReply
}

/// The push relay's HTTP client (GRE-284). Wire formats: `app/gre-284-relay-step1-plan.md`.
///
/// The Google ID token goes only in the `Authorization` header. Nothing here logs the token,
/// the address or the Apple push token.
public struct PushRelayClient: Sendable {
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

    /// Registers this Mac for `address`. Re-registering the same device keeps its `pushKey`.
    public func register(
        idToken: String, address: String, deviceId: String, apnsToken: String,
        environment: PushEnvironment, mode: PushMode
    ) async throws -> (pushKey: String, labelIds: [String]) {
        let object = try await post("register", idToken: idToken, body: [
            "address": address, "deviceId": deviceId, "apnsToken": apnsToken,
            "environment": environment.rawValue, "mode": mode.rawValue,
        ])
        guard let pushKey = object["pushKey"] as? String,
              let labelIds = object["labelIds"] as? [String] else { throw PushRelayError.malformedReply }
        return (pushKey, labelIds)
    }

    /// True when no registration for `address` remains, so the caller should stop Gmail's watch.
    public func unregister(idToken: String, address: String, deviceId: String) async throws -> Bool {
        let object = try await post("unregister", idToken: idToken,
                                    body: ["address": address, "deviceId": deviceId])
        guard let last = object["last"] as? Bool else { throw PushRelayError.malformedReply }
        return last
    }

    private func post(_ path: String, idToken: String, body: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(idToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw PushRelayError.malformedReply }
        guard http.statusCode == 200 else { throw PushRelayError.refused(status: http.statusCode) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PushRelayError.malformedReply
        }
        return object
    }
}

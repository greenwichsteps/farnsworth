import Foundation

/// This Mac's Apple push token (GRE-284), as lowercase hex.
///
/// macOS hands it to the app delegate some time after launch, and may never (offline, no entitlement).
/// Whatever registers this Mac with the relay asks `next()`, which answers at once when the token is
/// known and otherwise waits for `set`.
@MainActor
public final class PushToken {
    public static let shared = PushToken()

    public private(set) var hex: String?
    private var waiters: [CheckedContinuation<String, Never>] = []

    public init() {}

    /// Stores the token the system delivered and wakes everyone waiting on `next()`. True when it
    /// differs from the previous one (the first counts): a changed token means the relay holds a stale
    /// one, so the caller re-registers.
    @discardableResult public func set(_ data: Data) -> Bool {
        let value = data.map { String(format: "%02x", $0) }.joined()
        let changed = value != hex
        hex = value
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume(returning: value) }
        return changed
    }

    /// The token: at once when known, else as soon as `set` delivers it.
    public func next() async -> String {
        if let hex { return hex }
        return await withCheckedContinuation { waiters.append($0) }
    }
}

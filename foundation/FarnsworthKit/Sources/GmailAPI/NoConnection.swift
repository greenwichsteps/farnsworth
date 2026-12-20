import Foundation

/// This Mac could not reach Google at all: no network, the connection dropped, or the name would not
/// resolve (GRE-556). Decided from the error, like `SignInExpired`, because once an error is prose
/// "offline" and "Gmail refused" cannot be told apart, and Settings > Accounts says Offline for one and
/// Could not sync for the other. `URLSession` throws these as they are; nothing here wraps them.
public enum NoConnection {
    /// Nothing left the Mac, or nothing reached Google. Not `.timedOut`: a slow Gmail is not offline.
    public static let codes: Set<URLError.Code> = [
        .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
        .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff,
    ]

    /// The one place the question is answered, so no caller re-derives it from a message.
    public static func matches(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return codes.contains(urlError.code)
    }
}

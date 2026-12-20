import Foundation

/// Where reports go. A constant the founder can change; the app holds no secret for it (GRE-580).
public enum FeedbackEndpoint {
    public static let url = URL(string: "https://farnsworthsteps.com/api/feedback")!
}

public enum FeedbackSendResult: Equatable, Sendable {
    case sent
    /// No connection: the form keeps everything for another try.
    case offline
    /// 429 from the Worker's per-install, per-IP or overall limits.
    case rateLimited
    /// The request went out but no answer came back (a timeout, a dropped connection): it may have
    /// arrived. Try Again is safe, since the report id makes a resend one row (review M7).
    case unconfirmed
    case failed
}

public protocol FeedbackSending: Sendable {
    func send(_ report: FeedbackReport) async -> FeedbackSendResult
}

public struct HTTPFeedbackSender: FeedbackSending {
    let url: URL
    let session: URLSession

    public init(url: URL = FeedbackEndpoint.url, session: URLSession = .shared) {
        self.url = url
        self.session = session
    }

    public func send(_ report: FeedbackReport) async -> FeedbackSendResult {
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            request.httpBody = try report.encoded()
            let (_, response) = try await session.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode {
            case 200?: return .sent
            case 429?: return .rateLimited
            default: return .failed
            }
        } catch let error as URLError {
            if Self.offlineCodes.contains(error.code) { return .offline }
            if Self.unconfirmedCodes.contains(error.code) { return .unconfirmed }
            return .failed
        } catch {
            return .failed
        }
    }

    /// Nothing left the Mac, or nothing reached the server.
    static let offlineCodes: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dataNotAllowed,
        .internationalRoamingOff, .dnsLookupFailed,
    ]
    /// The request may have been received.
    static let unconfirmedCodes: Set<URLError.Code> = [.timedOut, .networkConnectionLost]
}

/// A random id for this install, so the Worker can rate limit one Mac without knowing who it is. Made the
/// first time it is read and kept in `UserDefaults`. It is not personal data and it is shown in the
/// feedback preview.
public enum InstallToken {
    static let key = "feedbackInstallToken"

    public static func current(_ defaults: UserDefaults = .standard) -> String {
        if let existing = defaults.string(forKey: key), UUID(uuidString: existing) != nil { return existing }
        let made = UUID().uuidString.lowercased()
        defaults.set(made, forKey: key)
        return made
    }
}

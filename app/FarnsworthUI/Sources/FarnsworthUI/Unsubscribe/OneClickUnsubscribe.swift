import Foundation
import os

/// What an RFC 8058 one-click POST came to (GRE-574).
public enum OneClickResult: Sendable, Equatable {
    /// The sender answered 2xx.
    case done
    /// The sender answered, and not with 2xx. A redirect is here too: RFC 8058 forbids one.
    case refused(status: Int)
    /// No answer: offline, a timeout, a TLS failure.
    case unreachable
    /// Not an https URL with a host, so nothing was sent.
    case notAllowed
}

/// The POST, behind a seam so the coordinator's tests never touch the network.
public protocol OneClickUnsubscribing: Sendable {
    func post(_ url: URL) async -> OneClickResult
}

/// The coordinator's default: sends nothing. The app passes `LiveOneClickUnsubscriber`.
public struct NoOneClickUnsubscribe: OneClickUnsubscribing {
    public init() {}
    public func post(_ url: URL) async -> OneClickResult { .unreachable }
}

/// The one-click POST from the Mac to the sender's https endpoint (app/gre-574-unsubscribe-design.md).
///
/// The same privacy class as loading a remote image, so it carries nothing of the user's: an ephemeral
/// session with cookies, cache and credentials off, a fixed body, no redirect followed (RFC 8058 §3.2:
/// the sender MUST NOT redirect), and a timeout. The URL and its host are never logged.
public final class LiveOneClickUnsubscriber: OneClickUnsubscribing {
    private static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "unsubscribe")
    static let body = "List-Unsubscribe=One-Click"
    /// Review M7: fixed and generic, replacing CFNetwork's default (which names the app, its build and
    /// the OS version): the sender learns nothing about the Mac beyond the request itself.
    static let userAgent = "Mozilla/5.0"
    private let session: URLSession

    /// `protocolClasses` REPLACES the session's protocols, so a test's stub is the only way out.
    public init(protocolClasses: [AnyClass]? = nil) {
        session = URLSession(configuration: Self.configuration(protocolClasses: protocolClasses),
                             delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    static func configuration(protocolClasses: [AnyClass]?) -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.urlCredentialStorage = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 15
        c.timeoutIntervalForResource = 30
        c.waitsForConnectivity = false
        if let protocolClasses { c.protocolClasses = protocolClasses }
        return c
    }

    /// The request itself. Cookies are refused here AND by the session: a `URLProtocol` stub sits above
    /// the layer that adds a Cookie header, so a test can only see this flag and the configuration.
    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = Data(Self.body.utf8)
        return request
    }

    public func post(_ url: URL) async -> OneClickResult {
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else {
            Self.log.error("one-click: not an https URL, nothing sent")
            return .notAllowed
        }
        do {
            let (_, response) = try await session.data(for: Self.request(url))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            Self.log.info("one-click: answered \(status, privacy: .public)")
            return (200..<300).contains(status) ? .done : .refused(status: status)
        } catch {
            Self.log.error("one-click: no answer (\((error as? URLError)?.code.rawValue ?? 0, privacy: .public))")
            return .unreachable
        }
    }
}

/// Refuses every redirect, so the task completes with the 3xx itself.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

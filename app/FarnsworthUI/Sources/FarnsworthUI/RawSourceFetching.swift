import Foundation
import SwiftUI

/// Seam for View Raw Source (GRE-476): the message exactly as it arrived. The app injects a live
/// implementation wrapping the foundation `RawMessageFetcher`; `FarnsworthUI` stays `MailStore`-only
/// and never imports GmailSync, the same pattern as `BodyFetching` and `MailComposing`.
///
/// THROWING, unlike `BodyFetching`. A body fetch is best-effort because failing it just leaves the
/// pane with what it had, and the user did not ask for it. This one is an explicit request with a
/// window open waiting for it, so a failure has to be shown rather than swallowed into an empty
/// viewer that reads as "this message has no source".
public protocol RawSourceFetching: Sendable {
    /// `accountId` (GRE-205 bare-id scoping): a bare message id can exist in two accounts, so the
    /// fetch is requested against the message's OWN account, never guessed at the migrated account's
    /// credentials. Forward as Attachment sends this message's bytes to a third party, so a wrong
    /// account here would leak one account's message under the other account's name.
    func rawSource(messageID: String, accountId: String) async throws -> String
    /// The same message as BYTES, for forwarding it as an attachment. Separate from `rawSource`
    /// because that one decodes lossily on purpose — right for a viewer, corrupting for a `.eml`
    /// the recipient's client has to parse.
    func rawData(messageID: String, accountId: String) async throws -> Data
}

/// Default for tests and previews. Throws rather than returning "", so a missing injection surfaces
/// as an error the viewer reports instead of an empty document that looks like a real answer.
public struct NoRawSource: RawSourceFetching {
    public init() {}
    public struct NotConfigured: Error, LocalizedError {
        public var errorDescription: String? { "Raw source is not available." }
    }
    public func rawSource(messageID: String, accountId: String) async throws -> String { throw NotConfigured() }
    public func rawData(messageID: String, accountId: String) async throws -> Data { throw NotConfigured() }
}

private struct RawSourceFetchingKey: EnvironmentKey {
    static let defaultValue: any RawSourceFetching = NoRawSource()
}

public extension EnvironmentValues {
    var rawSource: any RawSourceFetching {
        get { self[RawSourceFetchingKey.self] }
        set { self[RawSourceFetchingKey.self] = newValue }
    }
}

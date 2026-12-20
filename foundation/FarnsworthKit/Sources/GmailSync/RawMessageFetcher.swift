import Foundation
import Compose   // Data(base64URLEncoded:)
import GmailAPI

/// The original RFC 2822 bytes of one message, for GRE-476's View Raw Source.
///
/// Not cached and not stored. A raw message is the whole thing including attachments, so keeping one
/// would cost as much as the mail itself for a view that is opened rarely and read once. Every other
/// fetcher here is local-first for exactly the opposite reason.
///
/// "Not cached" now includes the HTTP layer: the request goes through `LiveGmailAPI.getUncached`,
/// which sets a cache policy, because `URLSession.shared` would otherwise be free to write the whole
/// message to `~/Library/Caches/` where nothing the app owns would ever clean it up.
public struct RawMessageFetcher: Sendable {
    /// The response carried a `raw` field that is not valid base64url. Distinct from an empty one,
    /// because the viewer must not render a truncated or mangled response as a blank document: the
    /// whole design rule on this path is that an empty document would read as "this message has no
    /// source", which is never true (whole-branch review, finding 8).
    public struct Undecodable: Error, LocalizedError {
        public var errorDescription: String? { "The message could not be decoded." }
    }

    private let api: any GmailAPIClient
    public init(api: any GmailAPIClient) { self.api = api }

    /// The message as BYTES, exactly as it arrived.
    ///
    /// Separate from `raw` because the two want opposite things from the same fetch. The viewer wants
    /// a `String` and accepts a lossy decode, since showing mojibake beats showing nothing. Forwarding
    /// as an attachment must not lose a byte: the result is a `.eml` the recipient's client will
    /// parse, and a lossy round trip through UTF-8 would corrupt every 8-bit header and every
    /// non-ASCII body part in it before it was sent (GRE-476 follow-up).
    public func rawData(messageID: String) async throws -> Data {
        let encoded = try await api.messageRawBase64(id: messageID)
        // An absent `raw` field is "" and is passed through as an empty document; malformed bytes
        // THROW. The two are different answers and must not collapse into the same blank pane.
        guard !encoded.isEmpty else { return Data() }
        guard let data = Data(base64URLEncoded: encoded) else { throw Undecodable() }
        return data
    }

    /// The message as text. Decoding happens here rather than in `GmailAPI`, which has no
    /// dependencies and cannot see `Data(base64URLEncoded:)`.
    ///
    /// Real MIME is 7-bit ASCII with encoded words for anything else, but a sender can put raw UTF-8
    /// in a header or an 8-bit body part, and a broken sender can put bytes that are neither. The
    /// lossy decode is deliberate: showing mojibake beats showing nothing in a view whose entire job
    /// is to show what actually arrived.
    public func raw(messageID: String) async throws -> String {
        String(decoding: try await rawData(messageID: messageID), as: UTF8.self)
    }
}

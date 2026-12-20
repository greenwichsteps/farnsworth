import Foundation

/// What a metadata fetch returned, and what it could NOT return. The live client retries rate-limited
/// sub-requests for several rounds and then gives up; before 2026-09-25 it returned only what it had
/// and the rest vanished, so a sync under heavy rate limiting "succeeded" with messages missing and
/// nothing ever fetched them again. `missingIDs` makes that loss visible to the caller, which decides
/// what to do with it (see `SyncEngine`).
///
/// `goneIDs` is the third answer, and the one `missingIDs` used to swallow: Gmail said 404, the
/// message no longer exists (deleted between `history.list` and this fetch, which draft autosave and
/// sending do constantly). A gone id is not retried and is never in `missingIDs`, so it cannot cost a
/// backoff or reopen the backfill.
public struct MetadataBatch: Sendable {
    public var messages: [GmailMessageMeta]
    public var missingIDs: [String]
    public var goneIDs: [String]
    public init(messages: [GmailMessageMeta], missingIDs: [String], goneIDs: [String] = []) {
        self.messages = messages; self.missingIDs = missingIDs; self.goneIDs = goneIDs
    }
}

public protocol GmailAPIClient: Sendable {
    func profileHistoryId() async throws -> String
    func selfAddress() async throws -> String
    func listAllMessageIDs() async throws -> [String]
    /// The newest `limit` message ids (Spam and Trash included, like `listAllMessageIDs`), reading only
    /// the pages that takes (GRE-536).
    func listNewestMessageIDs(limit: Int) async throws -> [String]
    /// Every message id carrying `labelId` (`messages.list?labelIds=`), across every page. The label
    /// reconciliation after `historyTooOld` sets each stored message's membership of the label to
    /// exactly this, so `includeSpamTrash` must be true there: Gmail leaves Spam and Trash mail out of
    /// a listing otherwise, and that mail would lose its Unread, Starred and user labels.
    func listMessageIDs(labelId: String, includeSpamTrash: Bool) async throws -> [String]
    func messagesMetadata(ids: [String]) async throws -> MetadataBatch
    func history(startHistoryId: String) async throws -> (records: [GmailHistoryRecord], newHistoryId: String?)
    func listLabels() async throws -> [GmailLabel]
    func getLabel(id: String) async throws -> GmailLabel   // full resource incl. color (list omits color)
    /// Matching message ids, newest first, capped at `limit`. The cap is not optional: this paged to
    /// exhaustion at 500 a page, and every id returned becomes downstream work — a store read, an
    /// ingest, another read. A common word on a large mailbox was hundreds of pages (review I-4).
    func searchMessageIDs(query: String, limit: Int) async throws -> [String]
    /// Every message id in a thread (GRE-433). Gmail matches MESSAGES, so a search can hand back one
    /// message of a twelve-message conversation; this is how the other eleven are found. `minimal` is
    /// deliberate: the ids are all this needs, and the metadata is fetched in batches afterwards by
    /// the path that already knows how to ingest it.
    func threadMessageIDs(id: String) async throws -> [String]
    func modifyMessage(id: String, addLabelIds: [String], removeLabelIds: [String]) async throws
    /// One label change on many messages at once (`batchModify`, at most 1,000 ids), GRE-534.
    func batchModifyMessages(ids: [String], addLabelIds: [String], removeLabelIds: [String]) async throws
    /// `users.watch`: asks Gmail to publish to a Pub/Sub topic when the mailbox changes. Lasts about a
    /// week, so it is renewed. An empty `labelIds` watches every label.
    func watch(topicName: String, labelIds: [String]) async throws -> GmailWatch
    /// `users.stop`: ends the watch, so Gmail stops publishing for this mailbox.
    func stopWatch() async throws
    func sendRaw(_ rawBase64url: String, threadId: String?) async throws -> SentMessage
    func createDraft(_ rawBase64url: String, threadId: String?) async throws -> DraftRef
    func sendDraft(id: String) async throws -> SentMessage
    func updateDraft(id: String, _ rawBase64url: String, threadId: String?) async throws -> DraftRef
    func deleteDraft(id: String) async throws
    /// The id of the message a draft holds right now (`drafts.get`, `format=minimal`), GRE-198. Gmail
    /// gives a draft a new message id on every write, from any client, so a different id than the one
    /// this app last wrote means the draft was changed elsewhere. Nil when Gmail names none.
    func draftMessageID(id: String) async throws -> String?
    func listDrafts() async throws -> [DraftRef]
    func messageHeaders(id: String, headers: [String]) async throws -> GmailMessageMeta
    func messageFull(id: String) async throws -> GmailMessagePart
    /// The message exactly as it arrived: RFC 2822 bytes, base64url in `raw` (GRE-476 View Raw Source).
    ///
    /// Not derivable from anything we store. The sync keeps parsed html and plain text, and
    /// `messageFull` hands back a decoded part tree, so neither can reproduce the original headers,
    /// boundaries or encodings. That is exactly why a raw view is the one debugging tool a mail client
    /// cannot fake, and why the founder chose it over cheaper menu items (decision-log 2026-09-21).
    ///
    /// Returns the BASE64URL string, undecoded, and the name says so. `GmailAPI` has no dependencies
    /// and `Data(base64URLEncoded:)` lives in `Compose`, so decoding here would mean widening this
    /// target's dependencies for one method. `getAttachment` hands back base64url for the same reason
    /// and `GmailSync` decodes it; `RawMessageFetcher` does that here.
    func messageRawBase64(id: String) async throws -> String
    /// Fetch one attachment's bytes (base64url in `.data`) via messages.attachments.get.
    func getAttachment(messageId: String, attachmentId: String) async throws -> GmailMessagePart.PartBody
    func trashMessage(id: String) async throws
    func untrashMessage(id: String) async throws
    func createLabel(name: String) async throws -> GmailLabel
    func renameLabel(id: String, name: String) async throws -> GmailLabel
    func deleteLabel(id: String) async throws
    /// PATCH a label's name, colour or visibility (GRE-192 / GRE-217's write half).
    ///
    /// One method rather than three near-identical PATCHes, and every field optional, because Gmail's
    /// `users.labels.update` treats an omitted key as "leave it alone" and a present key as "set it".
    /// The encoder below uses `encodeIfPresent` for exactly that reason: an `Encodable` struct with
    /// plain optionals writes `null`, and `null` is not "leave alone" — it would clear the field.
    ///
    /// **Gmail rejects a colour outside its own palette with a 400.** It is not a free colour picker,
    /// which is why `LabelPalette` exists rather than a hex field.
    func updateLabel(id: String, name: String?, backgroundColor: String?, textColor: String?,
                     messageListVisibility: String?, labelListVisibility: String?) async throws -> GmailLabel
    func listFilters() async throws -> [GmailFilter]
    func createFilter(_ filter: GmailFilter) async throws -> GmailFilter
    func deleteFilter(id: String) async throws
    func getVacation() async throws -> GmailVacation
    func updateVacation(_ settings: GmailVacation) async throws -> GmailVacation
    func listSendAs() async throws -> [GmailSendAs]
}

public enum GmailError: Error, Sendable {
    case historyTooOld            // history.list 404: watermark expired -> caller full-resyncs
    case http(status: Int, body: String)
    /// A list endpoint's paging turned back on itself or ran past `GmailPaging.maxPages` (GRE-518).
    /// Thrown rather than looping forever or returning a partial list.
    case pagingStalled

    public var isRetryable: Bool {
        switch self {
        case .historyTooOld: return false
        // Gmail's hiccup, not a property of the request: the next sync asks again from the start.
        case .pagingStalled: return true
        case .http(let s, let b): return s == 429 || (500...599).contains(s) || (s == 403 && b.contains("rateLimitExceeded"))
        }
    }
}

extension GmailError: LocalizedError {
    /// A meaningful message instead of Foundation's generic "The operation couldn't be completed."
    /// Surfaces Gmail's own error text when the body carries it (e.g. "Invalid To header"), else a
    /// concise status-based message. Bridges across the compose seam: SwiftUI reads `.localizedDescription`.
    public var errorDescription: String? {
        switch self {
        case .historyTooOld:
            return "Mailbox history is too old to sync incrementally; a full resync is needed."
        case .pagingStalled:
            return "Gmail returned an inconsistent listing; it will be tried again."
        case .http(let status, let body):
            if let msg = GmailError.messageInBody(body) { return "Gmail: \(msg)" }
            switch status {
            case 401, 403:  return "Not authorized (HTTP \(status)); you may need to sign in again."
            case 429:       return "Gmail is rate-limiting requests; please try again shortly."
            case 500...599: return "Gmail is temporarily unavailable (HTTP \(status)); please try again shortly."
            default:        return "Gmail request failed (HTTP \(status))."
            }
        }
    }
    /// Best-effort extraction of `error.message` from a Gmail JSON error body.
    private static func messageInBody(_ body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = obj["error"] as? [String: Any],
              let msg = err["message"] as? String, !msg.isEmpty else { return nil }
        return msg
    }
}

/// The reply to `users.watch`: the mailbox's history id now, and when the watch lapses (epoch milliseconds,
/// as a string, which is how Gmail sends it).
public struct GmailWatch: Decodable, Sendable {
    public let historyId: String
    public let expiration: String
    public init(historyId: String, expiration: String) { self.historyId = historyId; self.expiration = expiration }
}

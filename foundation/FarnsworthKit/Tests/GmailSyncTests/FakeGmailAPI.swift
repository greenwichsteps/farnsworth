import Foundation
import GmailAPI
import Compose   // base64URLEncodedString, so the fake speaks the wire's encoding

final class FakeGmailAPI: GmailAPIClient, @unchecked Sendable {
    var historyId = "100"
    var fakeSelfAddress = "me@example.com"
    /// So a test can make the sign-in guard's CHECK fail, which is a different thing from the guard
    /// refusing and has its own rule (GRE-205).
    var selfAddressError: GmailError?
    var labels: [GmailLabel] = [GmailLabel(id: "INBOX", name: "Inbox", type: "system")]
    var messages: [GmailMessageMeta] = []
    var historyRecords: [GmailHistoryRecord] = []
    var newHistoryId: String? = "200"
    var throwHistoryTooOld = false

    func profileHistoryId() async throws -> String { historyId }
    func selfAddress() async throws -> String {
        if let selfAddressError { throw selfAddressError }
        return fakeSelfAddress
    }
    /// The transport's lane, as `LiveGmailAPI` applies it per request (2026-11-10): set both to make
    /// this fake's listing, metadata and history requests take turns the way the live client's do.
    var traffic: SyncTraffic?
    var trafficAccount: String?
    private func gated<T: Sendable>(_ op: @Sendable () async throws -> T) async throws -> T {
        guard let traffic, let trafficAccount else { return try await op() }
        return try await traffic.request(account: trafficAccount, op)
    }

    private(set) var listAllCalls = 0
    private(set) var listNewestLimits: [Int] = []
    /// How long a listing stays "in flight" (it is many pages live), and how many history calls landed
    /// while one was: the review found the backfill's listing outside the lane.
    var listDelay: Duration?
    private var listInFlight = 0
    private(set) var historyDuringList = 0
    func listAllMessageIDs() async throws -> [String] {
        try await gated {
            self.listAllCalls += 1
            if let listDelay = self.listDelay {
                self.flightLock.withLock { self.listInFlight += 1 }
                try? await Task.sleep(for: listDelay)
                self.flightLock.withLock { self.listInFlight -= 1 }
            }
            return self.messages.map(\.id)
        }
    }
    func listNewestMessageIDs(limit: Int) async throws -> [String] {
        listNewestLimits.append(limit)
        return Array(messages.map(\.id).prefix(limit))
    }
    private(set) var metadataRequests: [[String]] = []
    /// id -> how many more calls it stays unfetchable (`Int.max` = Gmail never serves it). Models a
    /// rate-limited or vanished message so a test can prove it is reported, not dropped.
    var unfetchable: [String: Int] = [:]
    /// ids Gmail answers 404 for: deleted between the history and the fetch. Reported in `goneIDs`
    /// and never served, whether or not the id is also in `messages` (still listed, already deleted).
    var gone: Set<String> = []
    /// Errors the next metadata calls throw, oldest first (a rate-limited request, GRE-584).
    var metadataErrors: [GmailError] = []
    /// GRE-584: how long a metadata call stays "in flight", and how many history calls arrived while one
    /// was, which is what Gmail's concurrent-request limit refused live.
    var metadataDelay: Duration?
    private let flightLock = NSLock()
    private var metadataInFlight = 0
    private(set) var historyDuringMetadata = 0
    private(set) var historyCalls = 0
    func messagesMetadata(ids: [String]) async throws -> MetadataBatch {
        try await gated { try await self.metadata(ids: ids) }
    }
    /// Run once, inside the next metadata call, before it answers with the messages as they were when
    /// it started: something the user does while a delta's fetch is in flight.
    var duringNextMetadata: (@Sendable () async throws -> Void)?
    private func metadata(ids: [String]) async throws -> MetadataBatch {
        metadataRequests.append(ids)
        let answer = messages
        if let during = duringNextMetadata {
            duringNextMetadata = nil
            try await during()
            return MetadataBatch(messages: answer.filter { ids.contains($0.id) }, missingIDs: [], goneIDs: [])
        }
        if !metadataErrors.isEmpty { throw metadataErrors.removeFirst() }
        if let metadataDelay {
            flightLock.withLock { metadataInFlight += 1 }
            try? await Task.sleep(for: metadataDelay)
            flightLock.withLock { metadataInFlight -= 1 }
        }
        var missing: [String] = []
        var goneNow: [String] = []
        for id in ids {
            if gone.contains(id) { goneNow.append(id); continue }
            if let n = unfetchable[id], n > 0 {
                missing.append(id)
                if n != Int.max { unfetchable[id] = n - 1 }
            }
        }
        let withheld = Set(missing).union(goneNow)
        return MetadataBatch(messages: messages.filter { ids.contains($0.id) && !withheld.contains($0.id) },
                             missingIDs: missing, goneIDs: goneNow)
    }
    func history(startHistoryId: String) async throws -> (records: [GmailHistoryRecord], newHistoryId: String?) {
        let page = try await gated { () -> HistoryPage in
            self.flightLock.withLock {
                self.historyCalls += 1
                if self.metadataInFlight > 0 { self.historyDuringMetadata += 1 }
                if self.listInFlight > 0 { self.historyDuringList += 1 }
            }
            if self.throwHistoryTooOld { throw GmailError.historyTooOld }
            return HistoryPage(records: self.historyRecords, newHistoryId: self.newHistoryId)
        }
        return (page.records, page.newHistoryId)
    }
    private struct HistoryPage: @unchecked Sendable { let records: [GmailHistoryRecord]; let newHistoryId: String? }
    var searchIDs: [String] = []
    var modifyBehavior: [String: GmailError] = [:]   // id -> error to throw; absent = success
    var modifiedIDs: [String] = []
    /// Simulates a transient `labels.list` failure, so a test can prove ingest survives one (GRE-437).
    var listLabelsError: GmailError?
    func listLabels() async throws -> [GmailLabel] {
        if let listLabelsError { throw listLabelsError }
        return labels
    }
    // getLabel returns the FULL resource (with color), mirroring the real API where list omits color.
    // Seed `labelDetails[id]` with a colored label; without a detail it falls back to the list entry.
    var labelDetails: [String: GmailLabel] = [:]
    var getLabelCalls: [String] = []   // resettable, so a test can measure ONE delta (GRE-437)
    var getLabelErrors: [String: GmailError] = [:]   // id -> error to throw (e.g. a transient 500)
    /// How long a `getLabel` stays in flight, and the most that were at once (review 1-sync-store #6).
    var getLabelDelay: Duration?
    private var getLabelInFlight = 0
    private(set) var getLabelPeak = 0
    func getLabel(id: String) async throws -> GmailLabel {
        flightLock.withLock {
            getLabelCalls.append(id)
            getLabelInFlight += 1
            getLabelPeak = max(getLabelPeak, getLabelInFlight)
        }
        defer { flightLock.withLock { getLabelInFlight -= 1 } }
        if let getLabelDelay { try? await Task.sleep(for: getLabelDelay) }
        if let err = getLabelErrors[id] { throw err }
        return labelDetails[id] ?? labels.first(where: { $0.id == id }) ?? GmailLabel(id: id)
    }
    /// Every `messages.list?labelIds=` listing, with whether it asked for Spam and Trash too.
    private(set) var labelListings: [(labelId: String, includeSpamTrash: Bool)] = []
    /// label id -> the error its listing throws (a listing that fails part way through a reconciliation).
    var labelListErrors: [String: GmailError] = [:]
    /// Runs after a label's listing is taken and before it is returned: a test's stand-in for a delta
    /// that lands between a listing and its application.
    var afterLabelListing: (@Sendable (String) async -> Void)?
    /// Gmail's own rule, which the reconciliation's correctness rests on: a listing leaves out Spam and
    /// Trash messages unless `includeSpamTrash` is set (or the label asked for IS Spam or Trash).
    func listMessageIDs(labelId: String, includeSpamTrash: Bool) async throws -> [String] {
        let ids = try await gated { () -> [String] in
            self.labelListings.append((labelId, includeSpamTrash))
            if let error = self.labelListErrors[labelId] { throw error }
            return self.messages.filter { m in
                let labels = m.labelIds ?? []
                guard labels.contains(labelId) else { return false }
                if !includeSpamTrash, labelId != "SPAM", labelId != "TRASH",
                   labels.contains("SPAM") || labels.contains("TRASH") { return false }
                return true
            }.map(\.id)
        }
        await afterLabelListing?(labelId)
        return ids
    }
    /// threadId -> every message id Gmail would report for it (GRE-433).
    var threadMessages: [String: [String]] = [:]
    private(set) var threadFetches: [String] = []
    func threadFetchesReset() { threadFetches = [] }
    func metadataRequestsReset() { metadataRequests = [] }
    func threadMessageIDs(id: String) async throws -> [String] {
        threadFetches.append(id)
        return threadMessages[id] ?? []
    }
    private(set) var lastSearchLimit: Int?
    var searchError: GmailError?
    func searchMessageIDs(query: String, limit: Int) async throws -> [String] {
        lastSearchLimit = limit
        if let searchError { throw searchError }
        return Array(searchIDs.prefix(limit))
    }
    /// The labels each `modifyMessage` asked for, so a test can assert WHAT was applied and not only
    /// that something was (GRE-481 follow-up: Put Back has to put INBOX on the wire).
    private(set) var modifyCalls: [(id: String, add: [String], remove: [String])] = []
    /// Every batchModify call, and what to throw for the next ones (one per call, in order; then none).
    private(set) var batchModifyCalls: [(ids: [String], add: [String], remove: [String])] = []
    var batchModifyErrors: [GmailError] = []
    /// Every `watch` and `stopWatch` call, and what `watch` answers.
    private(set) var watchCalls: [(topicName: String, labelIds: [String])] = []
    private(set) var stopWatchCalls = 0
    var watchReply = GmailWatch(historyId: "100", expiration: "1767225600000")
    func watch(topicName: String, labelIds: [String]) async throws -> GmailWatch {
        watchCalls.append((topicName, labelIds))
        return watchReply
    }
    func stopWatch() async throws { stopWatchCalls += 1 }
    func batchModifyMessages(ids: [String], addLabelIds: [String], removeLabelIds: [String]) async throws {
        batchModifyCalls.append((ids, addLabelIds, removeLabelIds))
        if !batchModifyErrors.isEmpty { throw batchModifyErrors.removeFirst() }
        // A `modifyBehavior` refusal stands for one that fails the REQUEST (an invalid label id), so it
        // fails the whole batch. A message that no longer exists does not: Gmail answers 204 and skips
        // it (live probe, 2026-11-03), so a `gone` id is simply passed over here.
        if let refused = ids.lazy.filter({ !self.gone.contains($0) })
            .compactMap({ self.modifyBehavior[$0] }).first { throw refused }
    }

    func modifyMessage(id: String, addLabelIds: [String], removeLabelIds: [String]) async throws {
        if gone.contains(id) { throw GmailError.http(status: 404, body: "Requested entity was not found.") }
        if let err = modifyBehavior[id] { throw err }
        modifiedIDs.append(id)
        modifyCalls.append((id, addLabelIds, removeLabelIds))
    }

    var sentRaws: [(raw: String, threadId: String?)] = []
    var createdDrafts: [(raw: String, threadId: String?)] = []
    var sentDraftIDs: [String] = []
    var nextDraftRef = DraftRef(draftId: "draft-1", messageId: "dmsg-1", threadId: "thread-1")
    var nextSentID = "sent-1"

    func sendRaw(_ rawBase64url: String, threadId: String?) async throws -> SentMessage {
        sentRaws.append((rawBase64url, threadId))
        return SentMessage(id: nextSentID, threadId: threadId ?? "thread-new")
    }
    var createDraftError: GmailError?
    func createDraft(_ rawBase64url: String, threadId: String?) async throws -> DraftRef {
        if let err = createDraftError { throw err }
        createdDrafts.append((rawBase64url, threadId)); return nextDraftRef
    }
    var sendDraftBehavior: [String: GmailError] = [:]   // draftId -> error to throw; absent = success
    var sendDraftTransportError: [String: URLError] = [:]   // draftId -> no network (review 3-compose-send #4)
    var sendDraftCalls: [String] = []                    // EVERY call, incl. throwing ones (for cap/backoff tests)
    func sendDraft(id: String) async throws -> SentMessage {
        sendDraftCalls.append(id)
        if let err = sendDraftBehavior[id] { throw err }
        if let err = sendDraftTransportError[id] { throw err }
        sentDraftIDs.append(id); return SentMessage(id: nextSentID, threadId: "thread-new")
    }
    var updatedDraftIDs: [String] = []
    var deletedDraftIDs: [String] = []
    /// Every update's raw message and thread, in order (GRE-512 Task 5).
    var updatedDrafts: [(id: String, raw: String, threadId: String?)] = []
    func updateDraft(id: String, _ rawBase64url: String, threadId: String?) async throws -> DraftRef {
        updatedDraftIDs.append(id)
        updatedDrafts.append((id, rawBase64url, threadId))
        // Gmail replaces the draft's message on update, so a new message id each time. Opt-in: nil
        // (the old behaviour) once the queue is empty.
        let messageId = updatedDraftMessageIDs.isEmpty ? nil : updatedDraftMessageIDs.removeFirst()
        return DraftRef(draftId: id, messageId: messageId, threadId: threadId)
    }
    var updatedDraftMessageIDs: [String] = []
    func deleteDraft(id: String) async throws { deletedDraftIDs.append(id) }
    /// What `draftMessageID` answers, per draft id (GRE-198); absent throws a 404, as Gmail does.
    var draftMessageIDs: [String: String] = [:]
    func draftMessageID(id: String) async throws -> String? {
        guard let m = draftMessageIDs[id] else { throw GmailError.http(status: 404, body: "not found") }
        return m
    }
    var drafts: [DraftRef] = []
    func listDrafts() async throws -> [DraftRef] { drafts }
    private(set) var messageHeadersCalls: [String] = []
    func messageHeaders(id: String, headers: [String]) async throws -> GmailMessageMeta {
        messageHeadersCalls.append(id)
        guard let m = messages.first(where: { $0.id == id }) else { throw GmailError.http(status: 404, body: "not found") }
        return m
    }

    var fullMessages: [String: GmailMessagePart] = [:]
    func messageFull(id: String) async throws -> GmailMessagePart {
        guard let p = fullMessages[id] else { throw GmailError.http(status: 404, body: "not found") }
        return p
    }

    /// Base64url, as the wire gives it, so a test exercises `RawMessageFetcher`'s decode rather than
    /// handing it a string it can pass straight through (GRE-476).
    var rawMessages: [String: String] = [:]
    /// Hand the stored string back verbatim instead of encoding it, so a test can feed the fetcher
    /// bytes that are NOT valid base64url.
    var rawIsPrebase64 = false
    func messageRawBase64(id: String) async throws -> String {
        guard let raw = rawMessages[id] else { throw GmailError.http(status: 404, body: "not found") }
        return rawIsPrebase64 ? raw : Data(raw.utf8).base64URLEncodedString()
    }

    var attachmentBodies: [String: GmailMessagePart.PartBody] = [:]   // attachmentId -> body (base64url `.data`)
    var getAttachmentError: GmailError?
    var getAttachmentCancels = false
    var getAttachmentCalls: [(messageId: String, attachmentId: String)] = []   // every call, to assert threading
    func getAttachment(messageId: String, attachmentId: String) async throws -> GmailMessagePart.PartBody {
        getAttachmentCalls.append((messageId: messageId, attachmentId: attachmentId))
        if getAttachmentCancels { throw CancellationError() }
        if let getAttachmentError { throw getAttachmentError }   // GRE-466: a chosen transient/permanent failure
        guard let b = attachmentBodies[attachmentId] else { throw GmailError.http(status: 404, body: "not found") }
        return b
    }

    var trashBehavior: [String: GmailError] = [:]   // id -> error to throw; absent = success
    /// When set, untrash reads this map instead of `trashBehavior`, so a test can fail a trash while
    /// the untrash behind it would succeed (the reorder that `MutationFlusher` must not allow).
    var untrashBehavior: [String: GmailError]? = nil
    var trashedIDs: [String] = []
    var untrashedIDs: [String] = []
    /// Trash and untrash calls that reached Gmail, in order ("trash:M1", "untrash:M1").
    var trashLog: [String] = []
    func trashMessage(id: String) async throws {
        if let err = trashBehavior[id] { throw err }
        trashedIDs.append(id)
        trashLog.append("trash:\(id)")
    }
    func untrashMessage(id: String) async throws {
        if let err = (untrashBehavior ?? trashBehavior)[id] { throw err }
        untrashedIDs.append(id)
        trashLog.append("untrash:\(id)")
    }

    var nextLabelNum = 1
    var deletedLabelIDs: [String] = []
    func createLabel(name: String) async throws -> GmailLabel {
        let l = GmailLabel(id: "Label_\(nextLabelNum)", name: name, type: "user")
        nextLabelNum += 1
        labels.append(l)
        return l
    }
    func renameLabel(id: String, name: String) async throws -> GmailLabel {
        let l = GmailLabel(id: id, name: name, type: "user")
        labels.removeAll { $0.id == id }
        labels.append(l)
        return l
    }
    /// Records exactly what was PATCHed, so a test can assert that an omitted field was omitted
    /// rather than sent as null — the distinction Gmail reads as "leave alone" versus "clear".
    var lastLabelPatch: (id: String, name: String?, background: String?, text: String?,
                         messageListVisibility: String?, labelListVisibility: String?)?
    func updateLabel(id: String, name: String?, backgroundColor: String?, textColor: String?,
                     messageListVisibility: String?, labelListVisibility: String?) async throws -> GmailLabel {
        lastLabelPatch = (id, name, backgroundColor, textColor, messageListVisibility, labelListVisibility)
        let existing = labels.first { $0.id == id }
        let colour = (backgroundColor == nil && textColor == nil)
            ? existing?.color
            : GmailLabel.Color(textColor: textColor, backgroundColor: backgroundColor)
        let l = GmailLabel(id: id, name: name ?? existing?.name, type: existing?.type ?? "user",
                           color: colour,
                           messageListVisibility: messageListVisibility ?? existing?.messageListVisibility,
                           labelListVisibility: labelListVisibility ?? existing?.labelListVisibility)
        labels.removeAll { $0.id == id }
        labels.append(l)
        return l
    }
    func deleteLabel(id: String) async throws {
        labels.removeAll { $0.id == id }
        deletedLabelIDs.append(id)
    }

    var filters: [GmailFilter] = []
    var nextFilterNum = 1
    var deletedFilterIDs: [String] = []
    var filterEvents: [String] = []   // "create:<id>" / "delete:<id>" — proves edit ordering
    func listFilters() async throws -> [GmailFilter] { filters }
    var createFilterError: Error?
    var deleteFilterError: Error?
    func createFilter(_ filter: GmailFilter) async throws -> GmailFilter {
        if let createFilterError { throw createFilterError }
        let created = GmailFilter(id: "Filter_\(nextFilterNum)", criteria: filter.criteria, action: filter.action)
        nextFilterNum += 1
        filters.append(created)
        filterEvents.append("create:\(created.id!)")
        return created
    }
    func deleteFilter(id: String) async throws {
        if let deleteFilterError { throw deleteFilterError }
        filters.removeAll { $0.id == id }
        deletedFilterIDs.append(id)
        filterEvents.append("delete:\(id)")
    }

    var vacation = GmailVacation(enableAutoReply: false)
    var updatedVacations: [GmailVacation] = []   // records what update sent
    func getVacation() async throws -> GmailVacation { vacation }
    func updateVacation(_ settings: GmailVacation) async throws -> GmailVacation {
        updatedVacations.append(settings)
        vacation = settings
        return settings
    }

    // Real Gmail returns "unspecified" for the primary (verificationStatus applies only to custom
    // aliases); the primary is verified via isPrimary, not this field.
    var sendAsAddresses: [GmailSendAs] = [GmailSendAs(sendAsEmail: "me@example.com", isPrimary: true,
                                                      isDefault: true,
                                                      verificationStatus: "verificationStatusUnspecified")]
    func listSendAs() async throws -> [GmailSendAs] { sendAsAddresses }
}

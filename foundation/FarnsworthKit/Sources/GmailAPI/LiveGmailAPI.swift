import Foundation

public struct LiveGmailAPI: GmailAPIClient {
    private let tokenProvider: any GmailTokenProvider
    private let base = "https://gmail.googleapis.com/gmail/v1/users/me"
    private let batchURL = "https://gmail.googleapis.com/batch/gmail/v1"
    /// The account this client speaks for, so its requests share that account's lane with the
    /// backfill (`SyncTraffic`). Nil only before an account exists (sign-in's own address check).
    private let account: String?
    private let traffic: SyncTraffic

    /// The most a request that is not the backfill's waits between retries, in all. The app's
    /// default is `foregroundRetryBudget`; the notification extension, which has about 30 seconds
    /// in all, passes far less.
    private let retryBudget: Double

    public init(tokenProvider: any GmailTokenProvider, account: String? = nil, traffic: SyncTraffic = .shared,
                retryBudget: Double = LiveGmailAPI.foregroundRetryBudget) {
        self.tokenProvider = tokenProvider
        self.account = account
        self.traffic = traffic
        self.retryBudget = retryBudget
    }

    // MARK: request helpers

    private func authedRequest(url: URL) async throws -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("Bearer \(try await tokenProvider.accessToken())", forHTTPHeaderField: "Authorization")
        return req
    }

    /// The backfill's requests take the background lane per ATTEMPT, so it never holds the lane while
    /// it waits to retry; every other request holds its place ahead of the backfill for its whole run,
    /// retries included, so what the user asked for is not crowded out again between tries.
    private func send(_ req: URLRequest) async throws -> Data {
        if account != nil, SyncTraffic.backfillAccount == account {
            return try await withBackoff { attempt in
                try await traffic.request(account: account) { try await self.attempt(req, attempt) }
            }
        }
        return try await traffic.request(account: account) {
            try await self.withBackoff(budget: self.retryBudget) { attempt in
                do { return try await self.attempt(req, attempt) }
                catch GmailError.http(let status, let body) where self.retryable(status, body) && status != 500
                        && status != 502 && status != 503 {
                    // Refused for the rate, not a server fault: the backfill stands down (SyncTraffic.refused).
                    if let account = self.account { await self.traffic.refused(account) }
                    throw GmailError.http(status: status, body: body)
                }
            }
        }
    }

    private func attempt(_ req: URLRequest, _ attempt: Int) async throws -> Data {
        // A token read now, per attempt, inside the lane: the one set when the request was built can
        // expire while it waits out a cooldown or retries (up to minutes), and Gmail's 401 then read as
        // "sign in again" for a sign-in that was fine (correctness review M2, 2026-11-11). The provider
        // hands back its cached token until it is near expiry, so this costs nothing in the usual case.
        var req = req
        req.setValue("Bearer \(try await tokenProvider.accessToken())", forHTTPHeaderField: "Authorization")
        var (data, status, body) = try await perform(req, attempt)
        // Refused as unauthorized (review 4-accounts-signin #4): a token revoked at
        // myaccount.google.com, or one that went stale early. Refreshed once and tried again, so a
        // revoked grant becomes "sign in again" at once (the refresh's `invalid_grant`), not an hour
        // of generic failures until the cached token's own expiry.
        if status == 401 {
            req.setValue("Bearer \(try await tokenProvider.accessTokenAfterRejection())", forHTTPHeaderField: "Authorization")
            (data, status, body) = try await perform(req, attempt)
        }
        if status >= 400 { throw GmailError.http(status: status, body: body ?? "") }
        return data
    }

    private func perform(_ req: URLRequest, _ attempt: Int) async throws -> (Data, Int, String?) {
        let started = Date()
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let body = status >= 400 ? String(data: data, encoding: .utf8) ?? "" : nil
        if let url = req.url {
            GmailRequestLog.record(method: req.httpMethod ?? "GET", url: url, status: status,
                                   started: started, attempt: attempt, body: body)
        }
        return (data, status, body)
    }

    /// The most a request that is not the backfill's waits between its retries, in all (review L2,
    /// 2026-11-11). It holds its account's place ahead of the backfill throughout, and the new-mail
    /// check waits behind it, so five Retry-afters of 2 minutes held new mail for ~10 minutes. Past
    /// this it fails, and the next check (or the user) tries again.
    public static let foregroundRetryBudget: Double = 60

    private func withBackoff(budget: Double = .infinity, _ op: (Int) async throws -> Data) async throws -> Data {
        var attempt = 0
        var waited = 0.0
        while true {
            do { return try await op(attempt) }
            catch GmailError.http(let status, let body) where retryable(status, body) && attempt < 5 {
                let delay = Self.retryDelay(attempt: attempt, body: body)
                guard waited + delay <= budget else { throw GmailError.http(status: status, body: body) }
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                waited += delay
                attempt += 1
            }
        }
    }

    /// Seconds before retry `attempt + 1`. Gmail's own "Retry after <time>" when it names one (GRE-584:
    /// retrying sooner is refused again and keeps the account throttled), capped at 2 minutes; else
    /// exponential backoff, as before. Jitter either way, so concurrent callers do not retry together.
    static func retryDelay(attempt: Int, body: String, now: Date = Date()) -> Double {
        let jitter = Double.random(in: 0...0.5)
        if let after = GmailRequestLog.retryAfter(in: body) {
            return min(max(after.timeIntervalSince(now), 1), 120) + jitter
        }
        return min(pow(2.0, Double(attempt)), 30) + jitter
    }

    private func retryable(_ status: Int, _ body: String) -> Bool {
        status == 429 || status == 500 || status == 502 || status == 503
            || (status == 403 && body.contains("rateLimitExceeded"))
    }

    private func get(_ path: String) async throws -> Data {
        try await send(try await authedRequest(url: URL(string: base + path)!))
    }

    /// A GET that must never reach `URLCache`.
    ///
    /// Everything here goes through `URLSession.shared`, which uses `URLCache.shared` with
    /// `.useProtocolCachePolicy`, and nothing in this project configures either. `format=raw` is the
    /// first endpoint that returns an ENTIRE message, attachments included, in one response, so if
    /// Google marks it `private` rather than `no-store` the whole thing lands in
    /// `~/Library/Caches/`, outside anything the app manages and outside GRE-465's sweep.
    /// `RawMessageFetcher` documents that raw messages are not cached, and this is what makes that
    /// true rather than hopeful (whole-branch review, finding 11). Measured against the live API it
    /// may well be `no-store` anyway; this costs one field and removes the need to find out.
    private func getUncached(_ path: String) async throws -> Data {
        var request = try await authedRequest(url: URL(string: base + path)!)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return try await send(request)
    }

    // MARK: GmailAPIClient

    public func profileHistoryId() async throws -> String {
        try JSONDecoder().decode(GmailProfile.self, from: try await get("/profile")).historyId
    }

    /// Uncached, and that is now a correctness requirement rather than tidiness (GRE-205).
    ///
    /// `AccountManager.adopt` decides whether a sign-in landed on the right mailbox by comparing THIS
    /// answer against the account row. A response served from `URLCache.shared` would describe the
    /// PREVIOUS account, so a wrong pick in Google's chooser would compare equal, return `.updated`,
    /// and pass the guard while reading green. Google very likely sends `no-store` here; this costs
    /// one field and removes the need to be right about that.
    public func selfAddress() async throws -> String {
        try JSONDecoder().decode(GmailProfile.self, from: try await getUncached("/profile")).emailAddress
    }

    public func listAllMessageIDs() async throws -> [String] {
        try await Self.collectMessageIDPages(limit: nil) { token, maxResults in try await self.messagePage(token, maxResults) }
    }

    public func listNewestMessageIDs(limit: Int) async throws -> [String] {
        try await Self.collectMessageIDPages(limit: limit) { token, maxResults in try await self.messagePage(token, maxResults) }
    }

    public func listMessageIDs(labelId: String, includeSpamTrash: Bool) async throws -> [String] {
        try await Self.collectMessageIDPages(limit: nil) { token, maxResults in
            try await self.get(Self.labelListPath(labelId: labelId, includeSpamTrash: includeSpamTrash,
                                                  maxResults: maxResults, pageToken: token))
        }
    }

    /// One page of a label's listing, as a path. The id is encoded strictly, like a search query
    /// (`GmailPaging.queryValue`): a user label's id is Gmail's own (`Label_123`), but nothing promises
    /// it stays URL-safe.
    static func labelListPath(labelId: String, includeSpamTrash: Bool, maxResults: Int, pageToken: String?) -> String {
        "/messages?labelIds=\(GmailPaging.queryValue(labelId))&includeSpamTrash=\(includeSpamTrash)"
            + "&maxResults=\(maxResults)" + GmailPaging.tokenParameter(pageToken)
    }

    private func messagePage(_ token: String?, _ maxResults: Int) async throws -> Data {
        try await get("/messages?includeSpamTrash=true&maxResults=\(maxResults)" + GmailPaging.tokenParameter(token))
    }

    /// The message listing's pages, newest first, stopping once `limit` ids are in hand (nil: to the
    /// end). Each request asks only for what is still needed, up to Gmail's 500. Static and given its
    /// fetch, like `collectDraftPages`, so the paging is testable without a network. The first sync
    /// wants the newest 2,000 and listed the WHOLE mailbox to get them: 269 pages on a 134k-message
    /// account (GRE-536).
    static func collectMessageIDPages(limit: Int?,
                                      fetch: (_ token: String?, _ maxResults: Int) async throws -> Data) async throws -> [String] {
        struct Page: Decodable { struct M: Decodable { let id: String }; let messages: [M]?; let nextPageToken: String? }
        var ids: [String] = []
        if let limit, limit <= 0 { return ids }
        try await GmailPaging.forEachPage { token in
            let wanted = limit.map { min(500, $0 - ids.count) } ?? 500
            let page = try JSONDecoder().decode(Page.self, from: try await fetch(token, wanted))
            ids.append(contentsOf: (page.messages ?? []).map(\.id))
            if let limit, ids.count >= limit {
                ids.removeLast(ids.count - limit)
                return nil
            }
            return page.nextPageToken
        }
        return ids
    }

    /// Between two batch requests of one fetch (GRE-584): a request is `GmailBatch.requestSize` (10)
    /// messages, 50 quota units, so 0.35 s apart is ~140 units per second, under Gmail's ~250 per user
    /// with room left for the new-mail check and the user's own actions. A delta's few new ids are one
    /// request: no pause.
    static let batchSpacing: Duration = .milliseconds(350)

    public func messagesMetadata(ids: [String]) async throws -> MetadataBatch {
        // A batch of N messages.get costs N*5 quota units in one burst; over ~250
        // units/sec, Gmail rate-limits the overflow sub-requests (they come back as
        // error envelopes and parse to nothing). So use modest batches and retry
        // whatever is still missing, backing off, until the set is complete. A 404 is
        // different: the message was deleted, so it is reported gone and never retried.
        try await GmailBatch.collectMetadata(ids: ids, fetch: batchFetch, sleep: { attempt in
            try await Task.sleep(nanoseconds: UInt64(min(pow(2.0, Double(attempt)), 16) * 1_000_000_000))
        }, pause: { try await Task.sleep(for: Self.batchSpacing) })
    }

    private func batchFetch(_ ids: [String]) async throws -> GmailBatch.MetadataParse {
        let boundary = "batch_farnsworth"
        var req = try await authedRequest(url: URL(string: batchURL)!)
        req.httpMethod = "POST"
        req.setValue("multipart/mixed; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = GmailBatch.requestBody(messageIDs: ids, boundary: boundary)
        return GmailBatch.parseMetadataResponse(try await send(req))
    }

    /// `addedOnly` asks Gmail for added messages alone (the notification extension's walk);
    /// otherwise every type the sync applies.
    public func history(startHistoryId: String) async throws -> (records: [GmailHistoryRecord], newHistoryId: String?) {
        try await history(startHistoryId: startHistoryId, addedOnly: false)
    }

    public func history(startHistoryId: String, addedOnly: Bool) async throws -> (records: [GmailHistoryRecord], newHistoryId: String?) {
        let types = addedOnly
            ? "&historyTypes=messageAdded"
            : "&historyTypes=messageAdded&historyTypes=messageDeleted&historyTypes=labelAdded&historyTypes=labelRemoved"
        struct Page: Decodable { let history: [GmailHistoryRecord]?; let historyId: String?; let nextPageToken: String? }
        var records: [GmailHistoryRecord] = []
        var newHistoryId: String?
        try await GmailPaging.forEachPage { token in
            let path = "/history?startHistoryId=\(startHistoryId)\(types)&maxResults=500"
                + GmailPaging.tokenParameter(token)
            let data: Data
            do {
                data = try await get(path)
            } catch GmailError.http(let status, _) where status == 404 {
                throw GmailError.historyTooOld
            }
            let page = try JSONDecoder().decode(Page.self, from: data)
            records.append(contentsOf: page.history ?? [])
            newHistoryId = page.historyId ?? newHistoryId
            return page.nextPageToken
        }
        return (records, newHistoryId)
    }

    public func listLabels() async throws -> [GmailLabel] {
        struct Resp: Decodable { let labels: [GmailLabel]? }
        return try JSONDecoder().decode(Resp.self, from: try await get("/labels")).labels ?? []
    }

    // users.labels.get returns the FULL label resource (incl. color), unlike list. Same id charset as
    // the rename/delete endpoints below, which also interpolate the id unescaped.
    public func getLabel(id: String) async throws -> GmailLabel {
        try JSONDecoder().decode(GmailLabel.self, from: try await get("/labels/\(id)"))
    }

    public func searchMessageIDs(query: String, limit: Int) async throws -> [String] {
        // A non-positive cap would send `maxResults=0` (or a negative, which Gmail rejects with a 400).
        // No current caller does it — `Search.run` defaults to 200 — but this is public with no stated
        // precondition, so answer it here rather than at the network.
        guard limit > 0 else { return [] }
        struct Page: Decodable { struct M: Decodable { let id: String }; let messages: [M]?; let nextPageToken: String? }
        var ids: [String] = []
        try await GmailPaging.forEachPage { token in
            // Ask for only what is still missing, so a small cap costs ONE small page rather than a
            // 500-id page we then throw away.
            let want = min(500, limit - ids.count)
            let path = Self.searchPath(query: query, maxResults: want, pageToken: token)
            let page = try JSONDecoder().decode(Page.self, from: try await get(path))
            ids.append(contentsOf: (page.messages ?? []).map(\.id))
            // Nil stops the paging once the cap is met, the same rule the loop's `while` held.
            return ids.count < limit ? page.nextPageToken : nil
        }
        return Array(ids.prefix(limit))
    }

    /// One page of a search, as a path. The query is encoded strictly (`GmailPaging.queryValue`): with
    /// `urlQueryAllowed` a `&` split it and a `+` arrived as a space (review 2026-09-28, C6).
    static func searchPath(query: String, maxResults: Int, pageToken: String?) -> String {
        "/messages?q=\(GmailPaging.queryValue(query))&maxResults=\(maxResults)" + GmailPaging.tokenParameter(pageToken)
    }

    public func modifyMessage(id: String, addLabelIds: [String], removeLabelIds: [String]) async throws {
        var req = try await authedRequest(url: URL(string: "\(base)/messages/\(id)/modify")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["addLabelIds": addLabelIds, "removeLabelIds": removeLabelIds])
        _ = try await send(req)
    }

    /// `users.messages.batchModify`: one label change applied to up to 1,000 messages in one request,
    /// the same quota per message as `modify` (GRE-534). Gmail answers 204 with no body, and ALSO when an
    /// id does not exist: it skips that one silently and changes the rest (live probe, 2026-11-03).
    public func batchModifyMessages(ids: [String], addLabelIds: [String], removeLabelIds: [String]) async throws {
        struct Body: Encodable { let ids: [String]; let addLabelIds: [String]; let removeLabelIds: [String] }
        _ = try await post("/messages/batchModify",
                           json: try JSONEncoder().encode(Body(ids: ids, addLabelIds: addLabelIds, removeLabelIds: removeLabelIds)))
    }

    public func watch(topicName: String, labelIds: [String]) async throws -> GmailWatch {
        // Both label keys are left out when no label is named, not sent empty.
        struct Body: Encodable { let topicName: String; let labelIds: [String]?; let labelFilterBehavior: String? }
        let body = Body(topicName: topicName,
                        labelIds: labelIds.isEmpty ? nil : labelIds,
                        labelFilterBehavior: labelIds.isEmpty ? nil : "INCLUDE")
        let data = try await post("/watch", json: try JSONEncoder().encode(body))
        return try JSONDecoder().decode(GmailWatch.self, from: data)
    }

    public func stopWatch() async throws {
        _ = try await post("/stop", json: Data("{}".utf8))
    }

    private func post(_ path: String, json: Data) async throws -> Data {
        var req = try await authedRequest(url: URL(string: base + path)!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = json
        return try await send(req)
    }

    public func sendRaw(_ rawBase64url: String, threadId: String?) async throws -> SentMessage {
        var body: [String: String] = ["raw": rawBase64url]
        if let t = threadId { body["threadId"] = t }
        let data = try await post("/messages/send", json: try JSONEncoder().encode(body))
        return try JSONDecoder().decode(SentMessage.self, from: data)
    }

    public func createDraft(_ rawBase64url: String, threadId: String?) async throws -> DraftRef {
        var message: [String: String] = ["raw": rawBase64url]
        if let t = threadId { message["threadId"] = t }   // omit rather than send null
        let data = try await post("/drafts", json: try JSONEncoder().encode(["message": message]))
        struct Resp: Decodable { let id: String; struct M: Decodable { let id: String?; let threadId: String? }; let message: M? }
        let r = try JSONDecoder().decode(Resp.self, from: data)
        return DraftRef(draftId: r.id, messageId: r.message?.id, threadId: r.message?.threadId)
    }

    public func sendDraft(id: String) async throws -> SentMessage {
        let data = try await post("/drafts/send", json: try JSONEncoder().encode(["id": id]))
        return try JSONDecoder().decode(SentMessage.self, from: data)
    }

    public func updateDraft(id: String, _ rawBase64url: String, threadId: String?) async throws -> DraftRef {
        var message: [String: String] = ["raw": rawBase64url]
        if let t = threadId { message["threadId"] = t }
        var req = try await authedRequest(url: URL(string: "\(base)/drafts/\(id)")!)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["message": message])
        let data = try await send(req)
        struct Resp: Decodable { let id: String; struct M: Decodable { let id: String?; let threadId: String? }; let message: M? }
        let r = try JSONDecoder().decode(Resp.self, from: data)
        return DraftRef(draftId: r.id, messageId: r.message?.id, threadId: r.message?.threadId)
    }

    /// Uncached: a cached answer would say the draft is unchanged, which is the one thing this exists
    /// to find out (GRE-198).
    public func draftMessageID(id: String) async throws -> String? {
        struct Resp: Decodable { struct M: Decodable { let id: String? }; let message: M? }
        return try JSONDecoder().decode(Resp.self, from: try await getUncached("/drafts/\(id)?format=minimal")).message?.id
    }

    public func deleteDraft(id: String) async throws {
        var req = try await authedRequest(url: URL(string: "\(base)/drafts/\(id)")!)
        req.httpMethod = "DELETE"
        _ = try await send(req)
    }

    /// EVERY draft in the account, following `nextPageToken` (GRE-512 final review, C2). One unpaged
    /// request returned only the newest page (100 by default), so reopening an older draft could not
    /// resolve its draft id, and a compose with no id used to save by CREATING a second draft.
    public func listDrafts() async throws -> [DraftRef] {
        try await Self.collectDraftPages { pageToken in
            try await get("/drafts?maxResults=500" + GmailPaging.tokenParameter(pageToken))
        }
    }

    /// The paging loop behind `listDrafts`, apart from the network so it can be tested: this type
    /// talks to `URLSession.shared` directly and has no injectable transport. `fetchPage` is handed
    /// nil for the first page, then each `nextPageToken`.
    static func collectDraftPages(fetchPage: (String?) async throws -> Data) async throws -> [DraftRef] {
        struct Resp: Decodable {
            struct D: Decodable { let id: String; struct M: Decodable { let id: String?; let threadId: String? }; let message: M? }
            let drafts: [D]?
            let nextPageToken: String?
        }
        var refs: [DraftRef] = []
        try await GmailPaging.forEachPage { pageToken in
            let data = try await fetchPage(pageToken)
            if data.isEmpty { return nil }   // 204 / empty
            let page = try JSONDecoder().decode(Resp.self, from: data)
            refs.append(contentsOf: (page.drafts ?? [])
                .map { DraftRef(draftId: $0.id, messageId: $0.message?.id, threadId: $0.message?.threadId) })
            return page.nextPageToken
        }
        return refs
    }

    public func messageHeaders(id: String, headers: [String]) async throws -> GmailMessageMeta {
        var path = "/messages/\(id)?format=metadata"
        for h in headers { path += "&metadataHeaders=\(GmailPaging.queryValue(h))" }
        return try JSONDecoder().decode(GmailMessageMeta.self, from: try await get(path))
    }

    public func threadMessageIDs(id: String) async throws -> [String] {
        struct Resp: Decodable { struct M: Decodable { let id: String }; let messages: [M]? }
        let r = try JSONDecoder().decode(Resp.self, from: try await get("/threads/\(id)?format=minimal"))
        return (r.messages ?? []).map(\.id)
    }

    public func messageFull(id: String) async throws -> GmailMessagePart {
        struct Resp: Decodable { let payload: GmailMessagePart? }
        let r = try JSONDecoder().decode(Resp.self, from: try await get("/messages/\(id)?format=full"))
        return r.payload ?? GmailMessagePart()
    }

    /// `format=raw` puts the whole RFC 2822 message in a base64url `raw` field. Handed back encoded;
    /// see the protocol for why the decode is `GmailSync`'s job. A message with no `raw` (which the
    /// API should not return, but Decodable cannot promise) comes back empty rather than throwing.
    public func messageRawBase64(id: String) async throws -> String {
        struct Resp: Decodable { let raw: String? }
        let r = try JSONDecoder().decode(Resp.self, from: try await getUncached("/messages/\(id)?format=raw"))
        return r.raw ?? ""
    }

    public func getAttachment(messageId: String, attachmentId: String) async throws -> GmailMessagePart.PartBody {
        try JSONDecoder().decode(GmailMessagePart.PartBody.self,
                                 from: try await get("/messages/\(messageId)/attachments/\(attachmentId)"))
    }

    public func trashMessage(id: String) async throws {
        _ = try await post("/messages/\(id)/trash", json: Data("{}".utf8))     // endpoint takes no body; empty JSON object is safe
    }
    public func untrashMessage(id: String) async throws {
        _ = try await post("/messages/\(id)/untrash", json: Data("{}".utf8))
    }

    public func createLabel(name: String) async throws -> GmailLabel {
        let data = try await post("/labels", json: try JSONEncoder().encode(["name": name]))
        return try JSONDecoder().decode(GmailLabel.self, from: data)
    }
    public func renameLabel(id: String, name: String) async throws -> GmailLabel {
        var req = try await authedRequest(url: URL(string: "\(base)/labels/\(id)")!)
        req.httpMethod = "PATCH"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["name": name])
        return try JSONDecoder().decode(GmailLabel.self, from: try await send(req))
    }
    public func updateLabel(id: String, name: String?, backgroundColor: String?, textColor: String?,
                            messageListVisibility: String?, labelListVisibility: String?) async throws -> GmailLabel {
        struct Patch: Encodable {
            struct Color: Encodable { let textColor: String?; let backgroundColor: String? }
            let name: String?
            let color: Color?
            let messageListVisibility: String?
            let labelListVisibility: String?
            // Declared, not synthesised: writing `encode(to:)` by hand suppresses the synthesised
            // `CodingKeys`.
            enum CodingKeys: String, CodingKey {
                case name, color, messageListVisibility, labelListVisibility
            }
            // Hand-written so an absent field is OMITTED rather than sent as `null`. Gmail reads an
            // omitted key as "leave it alone" and `null` as "clear it", so the default synthesised
            // encoding would wipe a label's colour on a plain rename.
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encodeIfPresent(name, forKey: .name)
                try c.encodeIfPresent(color, forKey: .color)
                try c.encodeIfPresent(messageListVisibility, forKey: .messageListVisibility)
                try c.encodeIfPresent(labelListVisibility, forKey: .labelListVisibility)
            }
        }
        let colour = (backgroundColor == nil && textColor == nil)
            ? nil : Patch.Color(textColor: textColor, backgroundColor: backgroundColor)
        var req = try await authedRequest(url: URL(string: "\(base)/labels/\(id)")!)
        req.httpMethod = "PATCH"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(
            Patch(name: name, color: colour,
                  messageListVisibility: messageListVisibility,
                  labelListVisibility: labelListVisibility))
        return try JSONDecoder().decode(GmailLabel.self, from: try await send(req))
    }

    public func deleteLabel(id: String) async throws {
        var req = try await authedRequest(url: URL(string: "\(base)/labels/\(id)")!)
        req.httpMethod = "DELETE"
        _ = try await send(req)
    }

    public func listFilters() async throws -> [GmailFilter] {
        try Self.decodeFilterList(try await get("/settings/filters"))
    }

    /// Parse a settings.filters.list response. Gmail returns 204 No Content (empty body)
    /// when the account has no filters, so an empty body maps to an empty list rather than a
    /// JSON-decode failure. `static` + internal so it is testable headlessly without a network.
    static func decodeFilterList(_ data: Data) throws -> [GmailFilter] {
        if data.isEmpty { return [] }   // 204 No Content: no filters on the account
        struct Resp: Decodable { let filter: [GmailFilter]? }
        return try JSONDecoder().decode(Resp.self, from: data).filter ?? []
    }
    public func createFilter(_ filter: GmailFilter) async throws -> GmailFilter {
        let body = GmailFilter(id: nil, criteria: filter.criteria, action: filter.action)  // never send id
        let data = try await post("/settings/filters", json: try JSONEncoder().encode(body))
        return try JSONDecoder().decode(GmailFilter.self, from: data)
    }
    public func deleteFilter(id: String) async throws {
        var req = try await authedRequest(url: URL(string: "\(base)/settings/filters/\(id)")!)
        req.httpMethod = "DELETE"
        _ = try await send(req)
    }

    public func getVacation() async throws -> GmailVacation {
        try JSONDecoder().decode(GmailVacation.self, from: try await get("/settings/vacation"))
    }
    public func updateVacation(_ settings: GmailVacation) async throws -> GmailVacation {
        var req = try await authedRequest(url: URL(string: "\(base)/settings/vacation")!)
        req.httpMethod = "PUT"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(settings)
        return try JSONDecoder().decode(GmailVacation.self, from: try await send(req))
    }

    public func listSendAs() async throws -> [GmailSendAs] {
        struct Resp: Decodable { let sendAs: [GmailSendAs]? }
        return try JSONDecoder().decode(Resp.self, from: try await get("/settings/sendAs")).sendAs ?? []
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0 ..< Swift.min($0 + size, count)]) }
    }
}

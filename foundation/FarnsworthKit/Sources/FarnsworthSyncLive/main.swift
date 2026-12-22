import Foundation
import GmailAPI
import GmailSync
import MailStore
import Compose

let dbURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".farnsworth-sync-live.sqlite")
// A key and ledger for each run: this harness has no keychain group, and keys outside it are what
// the queue's protection refuses to trust. A row a run leaves queued is dropped by the next run.
let store = try MailStore.onDisk(at: dbURL, queue: .ephemeral())
let api = LiveGmailAPI(tokenProvider: GoogleOAuth())
let engine = SyncEngine(api: api, store: store)

let phase = CommandLine.arguments.dropFirst().first ?? "full"
switch phase {
case "full":
    try await engine.fullSync()
    print("full sync done")
case "delta":
    try await engine.incrementalDelta()
    print("delta done")
case "verify":
    let v = try await engine.verify()
    print("verify: missing=\(v.missing) extra=\(v.extra)")
case "order":
    // Progressive sync (2026-09-25) fetches the FIRST N listed ids as "the newest N". Gmail's
    // reference does not promise list order, so this checks it against internalDate.
    let ids = Array(try await api.listAllMessageIDs().prefix(200))
    let metas = try await api.messagesMetadata(ids: ids).messages
    let dateByID = Dictionary(metas.map { ($0.id, Int64($0.internalDate ?? "") ?? 0) },
                              uniquingKeysWith: { a, _ in a })
    let dates = ids.compactMap { dateByID[$0] }
    let inversions = zip(dates, dates.dropFirst()).filter { $0 < $1 }.count
    print("order: \(dates.count) of the first \(ids.count) listed ids fetched; \(inversions) out of newest-first order")
case "search":
    let query = CommandLine.arguments.dropFirst(2).joined(separator: " ")
    let results = try await Search(api: api, store: store, accountId: Account.migratedID).run(query)
    print("search: \(results.matched.count) local/store hits, \(results.serverOnlyIDs.count) server-only")
    if let error = results.serverError { print("search: Gmail's half failed: \(error.localizedDescription)") }
    for m in results.matched.prefix(20) {
        print("  \(m.id)  \(m.subject ?? "(no subject)")")
    }
case "star":
    let id = CommandLine.arguments.dropFirst(2).first ?? ""
    // The CLI is single-account by nature (GRE-205 Task 8): it always acts on its one account.
    try await store.setStarred(messageID: id, accountId: Account.migratedID, true)
    reportRejections(try await MutationFlusher(api: api, store: store).flush())
    let meta = try await api.messagesMetadata(ids: [id]).messages.first
    print("star \(id): server labels = \(meta?.labelIds ?? [])")
case "send":
    let a = Array(CommandLine.arguments.dropFirst(2))
    // The CLI is single-account by nature (GRE-205 Task 8).
    let sent = try await Composer(api: api, store: store, accountId: Account.migratedID)
        .send(to: [a.first ?? ""], subject: a.dropFirst().first ?? "", text: a.dropFirst(2).joined(separator: " "))
    let meta = try await api.messageHeaders(id: sent.id, headers: ["Subject"])
    let subj = (meta.payload?.headers ?? []).first { $0.name.lowercased() == "subject" }?.value ?? "(none)"
    print("send: id=\(sent.id) thread=\(sent.threadId) subject=\(subj)")
case "reply":
    let a = Array(CommandLine.arguments.dropFirst(2))
    // The CLI is single-account by nature (GRE-205 Task 8).
    let sent = try await Composer(api: api, store: store, accountId: Account.migratedID)
        .reply(toMessageID: a.first ?? "", text: a.dropFirst().joined(separator: " "))
    print("reply: id=\(sent.id) thread=\(sent.threadId) (should match parent's threadId)")
case "draft":
    let a = Array(CommandLine.arguments.dropFirst(2))
    // The CLI is single-account by nature (GRE-205 Task 8).
    let ref = try await Composer(api: api, store: store, accountId: Account.migratedID)
        .saveDraft(to: [a.first ?? ""], subject: a.dropFirst().first ?? "", text: a.dropFirst(2).joined(separator: " "))
    print("draft: draftId=\(ref.draftId) messageId=\(ref.messageId ?? "-") thread=\(ref.threadId ?? "-")")
case "body":
    let id = CommandLine.arguments.dropFirst(2).first ?? ""
    // GRE-188: inline images go beside the CLI's own store, never into the app's cache.
    let images = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".farnsworth-sync-live-images")
    let parsed = try await BodyFetcher(api: api, store: store, inlineImageDirectory: images).fetchBody(messageID: id)
    print("body \(id): plain=\(parsed.plain?.count ?? 0) chars, html=\(parsed.html?.count ?? 0) chars, attachments=\(parsed.attachments.count), inline images=\(parsed.inlineImages.count)")
    for a in parsed.attachments {
        print("  - \(a.filename ?? "(no name)")  \(a.mimeType ?? "")  \(a.size ?? 0)B  id=\(a.attachmentId.prefix(16))")
    }
case "attachment":
    // attachment <messageId> <attachmentId> [outfile] — fetch one received attachment's bytes.
    // Get the attachmentId from `body <messageId>` first.
    let a = Array(CommandLine.arguments.dropFirst(2))
    let msgID = a.first ?? ""
    let attID = a.dropFirst().first ?? ""
    let bytes = try await AttachmentFetcher(api: api).fetch(Attachment(id: attID, messageId: msgID))
    if let out = a.dropFirst(2).first {
        try bytes.write(to: URL(fileURLWithPath: out))
        print("attachment \(attID.prefix(16)): wrote \(bytes.count)B to \(out)")
    } else {
        print("attachment \(attID.prefix(16)): fetched \(bytes.count)B (pass an outfile to save it)")
    }
case "trash":
    let id = CommandLine.arguments.dropFirst(2).first ?? ""
    // The CLI is single-account by nature (GRE-205 Task 8).
    try await store.trash(messageID: id, accountId: Account.migratedID)
    reportRejections(try await MutationFlusher(api: api, store: store).flush())
    let meta = try await api.messagesMetadata(ids: [id]).messages.first
    print("trash \(id): server labels = \(meta?.labelIds ?? [])")
case "untrash":
    let id = CommandLine.arguments.dropFirst(2).first ?? ""
    // The CLI is single-account by nature (GRE-205 Task 8).
    try await store.untrash(messageID: id, accountId: Account.migratedID)
    reportRejections(try await MutationFlusher(api: api, store: store).flush())
    let meta = try await api.messagesMetadata(ids: [id]).messages.first
    print("untrash \(id): server labels = \(meta?.labelIds ?? [])")
// GRE-527: raw, store-free probes of what Gmail itself does to a message's labels. `trash` and
// `untrash` above go through this CLI's own store, which may not hold the message being probed.
case "labels":
    // labels <messageId> — read-only: the server's labels for one message.
    let id = CommandLine.arguments.dropFirst(2).first ?? ""
    let meta = try await api.messagesMetadata(ids: [id]).messages.first
    print("labels \(id): \(meta?.labelIds ?? [])")
case "rawtrash":
    // rawtrash <messageId> — messages.trash, then the server's labels.
    let id = CommandLine.arguments.dropFirst(2).first ?? ""
    try await api.trashMessage(id: id)
    let meta = try await api.messagesMetadata(ids: [id]).messages.first
    print("rawtrash \(id): \(meta?.labelIds ?? [])")
case "modify":
    // modify <messageId> +LABEL -LABEL ... — messages.modify, then the server's labels.
    let a = Array(CommandLine.arguments.dropFirst(2))
    let id = a.first ?? ""
    let add = a.dropFirst().filter { $0.hasPrefix("+") }.map { String($0.dropFirst()) }
    let remove = a.dropFirst().filter { $0.hasPrefix("-") }.map { String($0.dropFirst()) }
    try await api.modifyMessage(id: id, addLabelIds: add, removeLabelIds: remove)
    let meta = try await api.messagesMetadata(ids: [id]).messages.first
    print("modify \(id) +\(add) -\(remove): \(meta?.labelIds ?? [])")
case "uploadprobe":
    // uploadprobe <MB,MB,...> [json] (GRE-293): for each size, a draft to yourself holding one random
    // (incompressible) file of that many MB, created through the UPLOAD endpoint (`uploadType=media`,
    // the message as raw RFC 822 bytes), or with `json` through today's `raw` field. Prints Gmail's
    // answer and the size it recorded, then DELETES the draft (permanent; nothing goes to Trash) and
    // checks it is gone. Sends nothing. Ends where it started.
    //
    // uploadprobe <MB,...> send (GRE-293, 2026-11-26): SENDS each message to yourself through the
    // upload endpoint's messages.send, prints whether Gmail took it, then moves it to Trash (this
    // app's scopes cannot delete forever; Trash empties itself after 30 days). Founder's go only.
    let a = Array(CommandLine.arguments.dropFirst(2))
    let sizes = (a.first ?? "").split(separator: ",").compactMap { Double($0) }
    let viaJSON = a.dropFirst().first == "json"
    // `sendjson`: the same send, through the route the app uses (messages.send with the JSON `raw`).
    let viaSendJSON = a.dropFirst().first == "sendjson"
    let viaSend = a.dropFirst().first == "send" || viaSendJSON
    let token: String
    do { token = try await GoogleOAuth().accessTokenSilent() } catch { print("no silent sign-in: \(error)"); exit(2) }
    let me = try await api.selfAddress()
    for mb in sizes {
        var bytes = Data(count: Int(mb * 1_000_000))
        bytes.withUnsafeMutableBytes { buf in
            var g = SystemRandomNumberGenerator()
            for i in stride(from: 0, to: buf.count - 7, by: 8) { buf.storeBytes(of: g.next(), toByteOffset: i, as: UInt64.self) }
        }
        let raw = MIMEBuilder().build(OutgoingMessage(to: [me],
            subject: "Farnsworth \(viaSend ? "send" : "upload") probe \(mb) MB (deleting)",
            text: viaSend ? "Size probe, moved to Trash at once." : "Probe draft, deleted at once.",
            attachments: [OutgoingAttachment(filename: "probe.bin", mimeType: "application/octet-stream", data: bytes)]))
        var req: URLRequest
        if viaSendJSON {
            req = URLRequest(url: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/messages/send")!)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(["raw": raw.base64URLEncodedString()])
        } else if viaSend {
            req = URLRequest(url: URL(string: "https://gmail.googleapis.com/upload/gmail/v1/users/me/messages/send?uploadType=media")!)
            req.setValue("message/rfc822", forHTTPHeaderField: "Content-Type")
            req.httpBody = raw
        } else if viaJSON {
            req = URLRequest(url: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/drafts")!)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(["message": ["raw": raw.base64URLEncodedString()]])
        } else {
            req = URLRequest(url: URL(string: "https://gmail.googleapis.com/upload/gmail/v1/users/me/drafts?uploadType=media")!)
            req.setValue("message/rfc822", forHTTPHeaderField: "Content-Type")
            req.httpBody = raw
        }
        req.httpMethod = "POST"
        req.timeoutInterval = 600
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let sent = req.httpBody?.count ?? 0
        let start = Date()
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let secs = String(format: "%.1f", Date().timeIntervalSince(start))
        let mime = String(format: "%.1f", Double(raw.count) / 1_000_000)
        let body = String(data: data, encoding: .utf8) ?? ""
        print("\(viaSendJSON ? "sendjson" : viaSend ? "send" : viaJSON ? "json" : "upload") file \(mb) MB, message \(mime) MB, request \(String(format: "%.1f", Double(sent) / 1_000_000)) MB: HTTP \(status) in \(secs) s")
        guard status == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let draftId = obj["id"] as? String else { print("  answer: \(body.prefix(400))"); continue }
        if viaSend {
            // Sent: wait for the copy to land in the inbox (a bounce would arrive instead), then
            // Trash it. `draftId` is the sent message's id here.
            try await Task.sleep(for: .seconds(20))
            var check = URLRequest(url: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/messages/\(draftId)?format=minimal")!)
            check.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (cd, _) = try await URLSession.shared.data(for: check)
            let o = (try? JSONSerialization.jsonObject(with: cd)) as? [String: Any]
            print("  sent \(draftId) sizeEstimate \(o?["sizeEstimate"] ?? "?") labels \(o?["labelIds"] ?? "?")")
            try await api.trashMessage(id: draftId)
            print("  moved to Trash")
            continue
        }
        let messageId = (obj["message"] as? [String: Any])?["id"] as? String ?? "-"
        var check = URLRequest(url: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/messages/\(messageId)?format=minimal")!)
        check.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (cd, _) = try await URLSession.shared.data(for: check)
        let size = ((try? JSONSerialization.jsonObject(with: cd)) as? [String: Any])?["sizeEstimate"] ?? "?"
        print("  draft \(draftId) message \(messageId) sizeEstimate \(size)")
        try await api.deleteDraft(id: draftId)
        var gone = URLRequest(url: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/drafts/\(draftId)")!)
        gone.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, gr) = try await URLSession.shared.data(for: gone)
        print("  deleted; drafts.get now HTTP \((gr as? HTTPURLResponse)?.statusCode ?? -1)")
    }
case "batchmodify":
    // batchmodify <id,id,...> +LABEL -LABEL ... — messages.batchModify, then each message's labels (GRE-534).
    let a = Array(CommandLine.arguments.dropFirst(2))
    let ids = (a.first ?? "").split(separator: ",").map(String.init)
    // Silent token first: an unattended probe must fail rather than open a browser sign-in.
    do { _ = try await GoogleOAuth().accessTokenSilent() } catch { print("no silent sign-in: \(error)"); exit(2) }
    let add = a.dropFirst().filter { $0.hasPrefix("+") }.map { String($0.dropFirst()) }
    let remove = a.dropFirst().filter { $0.hasPrefix("-") }.map { String($0.dropFirst()) }
    do {
        try await api.batchModifyMessages(ids: ids, addLabelIds: add, removeLabelIds: remove)
        print("batchmodify \(ids) +\(add) -\(remove): OK")
    } catch {
        print("batchmodify \(ids) +\(add) -\(remove): THREW \(error)")
    }
    let batch = try await api.messagesMetadata(ids: ids)
    for m in batch.messages { print("  \(m.id): \(m.labelIds ?? [])") }
    if !batch.missingIDs.isEmpty || !batch.goneIDs.isEmpty { print("  missing \(batch.missingIDs) gone \(batch.goneIDs)") }
case "label":
    let sub = CommandLine.arguments.dropFirst(2).first ?? ""
    // The CLI is single-account by nature (GRE-205 Task 8).
    let mgr = LabelManager(api: api, store: store, accountId: Account.migratedID)
    switch sub {
    case "create":
        let name = CommandLine.arguments.dropFirst(3).joined(separator: " ")
        let l = try await mgr.create(name: name)
        print("label create: \(l.id)  \(l.name)")
    case "rename":
        let a = Array(CommandLine.arguments.dropFirst(3))
        let l = try await mgr.rename(labelID: a.first ?? "", to: a.dropFirst().joined(separator: " "))
        print("label rename: \(l.id)  \(l.name)")
    case "delete":
        let id = CommandLine.arguments.dropFirst(3).first ?? ""
        try await mgr.delete(labelID: id)
        print("label delete: \(id) removed")
    default:
        print("usage: label create <name> | label rename <id> <name> | label delete <id>")
    }
case "category":
    let name = (CommandLine.arguments.dropFirst(2).first ?? "").lowercased()
    if let cat = MailCategory(rawValue: name) {
        let summaries = try await store.threadSummaries(inCategory: cat,
                                                        accounts: Set(try await store.accounts().map(\.id)))
        print("category \(cat.displayName): \(summaries.count) threads")
        for su in summaries.prefix(15) { print("  \(su.id)  \(su.participants.first ?? "")  \(su.snippet ?? "")") }
    } else {
        print("usage: category <primary|social|promotions|updates|forums>")
    }
case "recategorize":
    let a = Array(CommandLine.arguments.dropFirst(2))
    let threadID = a.first ?? ""
    if let cat = MailCategory(rawValue: (a.dropFirst().first ?? "").lowercased()) {
        // The CLI is single-account by nature (GRE-205 Task 8).
        try await store.recategorize(threadID: threadID, accountId: Account.migratedID, to: cat)
        reportRejections(try await MutationFlusher(api: api, store: store).flush())
        let msgs = try await store.messages(inThread: threadID, accountId: Account.migratedID)
        let meta = try await api.messagesMetadata(ids: msgs.map(\.id)).messages
        print("recategorize \(threadID) -> \(cat.labelID): server labels = \(meta.map { $0.labelIds ?? [] })")
    } else {
        print("usage: recategorize <threadID> <primary|social|promotions|updates|forums>")
    }
case "filter":
    let sub = CommandLine.arguments.dropFirst(2).first ?? ""
    let mgr = FilterManager(api: api)
    switch sub {
    case "list":
        let filters = try await mgr.list()
        if filters.isEmpty { print("filter list: (none)") }
        for f in filters { print("filter \(f.id ?? "?"): \(summarizeFilter(f))") }
    case "create":
        let created = try await mgr.create(parseFilter(Array(CommandLine.arguments.dropFirst(3))))
        print("filter create: \(created.id ?? "?")  \(summarizeFilter(created))")
    case "delete":
        let id = CommandLine.arguments.dropFirst(3).first ?? ""
        try await mgr.delete(filterID: id)
        print("filter delete: \(id) removed")
    case "edit":
        let args = Array(CommandLine.arguments.dropFirst(3))
        let id = args.first ?? ""
        let updated = try await mgr.edit(filterID: id, to: parseFilter(Array(args.dropFirst())))
        print("filter edit: \(id) -> \(updated.id ?? "?")  \(summarizeFilter(updated))")
    default:
        print("usage: filter list | filter create <k=v ...> | filter delete <id> | filter edit <id> <k=v ...>")
    }
case "vacation":
    let sub = CommandLine.arguments.dropFirst(2).first ?? ""
    let responder = VacationResponder(api: api)
    switch sub {
    case "get":
        let v = try await responder.get()
        print("vacation get: enabled=\(v.enabled) subject=\(v.subject ?? "-") body=\(v.bodyPlainText ?? "-") "
            + "restrictContacts=\(v.restrictToContacts) start=\(v.start.map { "\($0)" } ?? "-") end=\(v.end.map { "\($0)" } ?? "-")")
    case "on":
        // Full replace (updateVacation is a PUT): this sends a FRESH responder, so it resets
        // restrictToContacts/Domain, bodyHtml, and any window. Fine for a dev harness "set a fresh
        // responder"; the real Settings UI must read-modify-write here too, not just for `off`.
        let args = Array(CommandLine.arguments.dropFirst(3))
        let subject = args.first ?? "Out of office"
        let body = args.dropFirst().joined(separator: " ")
        let updated = try await responder.update(VacationSettings(enabled: true, subject: subject, bodyPlainText: body))
        print("vacation on: enabled=\(updated.enabled) subject=\(updated.subject ?? "-")")
    case "off":
        // Read-modify-write (updateVacation is a full PUT): flip enabled, keep the saved message.
        var v = try await responder.get()
        v.enabled = false
        let updated = try await responder.update(v)
        print("vacation off: enabled=\(updated.enabled)")
    default:
        print("usage: vacation get | vacation on <subject> <body...> | vacation off")
    }
case "sendas":
    let sub = CommandLine.arguments.dropFirst(2).first ?? "list"
    switch sub {
    case "list":
        let addresses = try await SendAsManager(api: api).list()
        if addresses.isEmpty { print("sendas: (none)") }
        for a in addresses {
            let flags = [a.isPrimary ? "primary" : nil, a.isDefault ? "default" : nil,
                         a.treatAsAlias ? "alias" : nil, a.isVerified ? "verified" : "unverified"]
                .compactMap { $0 }.joined(separator: ",")
            let sig = a.signatureHTML.map { "sig(\($0.count) chars)" } ?? "no-sig"
            print("sendas \(a.email) [\(flags)] \(a.displayName ?? "-") \(sig)")
        }
    default:
        print("usage: sendas list")
    }
case "calendar":
    // Live checks C1 to C3 (app/contacts-calendar-design.md). Its own Keychain item, so the probe never
    // touches the app's tokens; asks for the calendar scope on top of Gmail's.
    let oauth = GoogleOAuth(accountID: "calendar-probe")
    await oauth.setRequestedScopes(AccountServices.requestedScopes([.calendar]))
    let cal = LiveCalendarAPI(tokenProvider: oauth)
    let args = Array(CommandLine.arguments.dropFirst(2))
    func describe(_ e: CalendarEvent) -> String {
        "event \(e.id) status \(e.status ?? "-") self \(e.attendees.first { $0.isSelf }?.responseStatus ?? "-") organizer \(e.organizerEmail ?? "-") start \(e.start ?? "-") summary \(e.summary ?? "-")"
    }
    do {
        switch args.first {
        case "find":        // calendar find <iCalUID> [recurrenceId]
            guard args.count > 1 else {
                print("usage: calendar find <iCalUID> [recurrenceId]")
                break
            }
            let e = try await cal.event(iCalUID: args[1], recurrenceId: args.count > 2 ? args[2] : nil)
            print(e.map(describe) ?? "not on the calendar")
        case "respond":     // calendar respond <eventId> <email> <accepted|tentative|declined> <all|externalOnly|none>
            guard args.count > 4, let answer = CalendarAnswer(rawValue: args[3]) else {
                print("usage: calendar respond <eventId> <email> <accepted|tentative|declined> <all|externalOnly|none>")
                break
            }
            let e = try await cal.respond(eventId: args[1], email: args[2], answer: answer, sendUpdates: args[4])
            print("answered: \(e.attendees.first { $0.isSelf }?.responseStatus ?? "-")")
        default:
            print("calendar find <iCalUID> [recurrenceId] | calendar respond <eventId> <email> <answer> <sendUpdates>")
        }
        // For the founder's C1 decision: what Google says this token may do.
        if let granted = await oauth.lastGrantedScopes() { print("granted scopes: \(granted.joined(separator: " "))") }
    } catch CalendarError.http(let status, _) {
        print("calendar HTTP \(status)")
        if let granted = await oauth.lastGrantedScopes() { print("granted scopes: \(granted.joined(separator: " "))") }
    } catch {
        // Type name only: an error's text can quote a response body.
        print("calendar failed: \(type(of: error))")
        if let granted = await oauth.lastGrantedScopes() { print("granted scopes: \(granted.joined(separator: " "))") }
    }
default:
    print("usage: FarnsworthSyncLive [full|delta|verify|search <query>|star <id>|trash <id>|untrash <id>|send <to> <subject> <body>|reply <messageID> <body>|draft <to> <subject> <body>|body <id>|label create <name>|rename <id> <name>|delete <id>|category <primary|social|promotions|updates|forums>|recategorize <threadID> <primary|social|promotions|updates|forums>|filter list|create <k=v ...>|delete <id>|edit <id> <k=v ...>|vacation get|on <subject> <body...>|off|sendas list|calendar find <iCalUID> [recurrenceId]|respond <eventId> <email> <answer> <sendUpdates>]")
}

/// Print whatever Gmail refused for good, so a verb that has quietly undone its own write says so.
///
/// Each of these verbs prints the server's labels straight afterwards, which would show the change
/// missing and leave the reader to work out why. `reason` carries Gmail's own message where the
/// error body had one, and this is the only place it is read: the app's status bar is one truncating
/// line in a narrow sidebar with nowhere to put it (GRE-415).
func reportRejections(_ rejected: [RejectedMutation]) {
    for r in rejected {
        print("""
            REJECTED \(r.kind) on \(r.messageID) \
            (add \(r.addedLabelIDs), remove \(r.removedLabelIDs)); local change undone: \(r.reason)
            """)
    }
}

func parseFilter(_ args: [String]) -> MailFilter {
    var c = MailFilter.Criteria()
    var a = MailFilter.Action()
    for arg in args {
        guard let eq = arg.firstIndex(of: "=") else { continue }
        let key = String(arg[..<eq]); let val = String(arg[arg.index(after: eq)...])
        switch key {
        case "from": c.from = val
        case "to": c.to = val
        case "subject": c.subject = val
        case "query": c.query = val
        case "negatedQuery": c.negatedQuery = val
        case "hasAttachment": c.hasAttachment = (val == "true")
        case "excludeChats": c.excludeChats = (val == "true")
        case "size": c.size = Int(val)
        case "sizeComparison": c.sizeComparison = val
        case "addLabel": a.addLabelIds.append(val)
        case "removeLabel": a.removeLabelIds.append(val)
        case "forward": a.forward = val
        default: break
        }
    }
    return MailFilter(criteria: c, action: a)
}

func summarizeFilter(_ f: MailFilter) -> String {
    var parts: [String] = []
    if let v = f.criteria.from { parts.append("from=\(v)") }
    if let v = f.criteria.to { parts.append("to=\(v)") }
    if let v = f.criteria.subject { parts.append("subject=\(v)") }
    if let v = f.criteria.query { parts.append("query=\(v)") }
    if !f.action.addLabelIds.isEmpty { parts.append("add=\(f.action.addLabelIds.joined(separator: ","))") }
    if !f.action.removeLabelIds.isEmpty { parts.append("remove=\(f.action.removeLabelIds.joined(separator: ","))") }
    if let v = f.action.forward { parts.append("forward=\(v)") }
    return parts.isEmpty ? "(empty)" : parts.joined(separator: " ")
}

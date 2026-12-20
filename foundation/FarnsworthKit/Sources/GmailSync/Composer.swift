import Foundation
import Compose
import GmailAPI
import MailStore

public struct Composer: Sendable {
    private let api: any GmailAPIClient
    private let store: MailStore
    /// The account this composer writes and resolves drafts under (GRE-512). `api` is already that
    /// account's own Gmail credentials; this is the local store's key for the same account, so a
    /// draft/message/label row this type writes and a Gmail draft id it resolves both land under the
    /// account it was built for, not a hardcoded one.
    private let accountId: String
    private let builder: MIMEBuilder

    public init(api: any GmailAPIClient, store: MailStore, accountId: String, builder: MIMEBuilder = MIMEBuilder()) {
        self.api = api; self.store = store; self.accountId = accountId; self.builder = builder
    }

    public func send(to: [String], cc: [String] = [], bcc: [String] = [], subject: String,
                     text: String? = nil, html: String? = nil,
                     attachments: [OutgoingAttachment] = [],
                     inReplyTo: String? = nil, references: [String] = [], threadId: String? = nil) async throws -> SentMessage {
        let raw = builder.build(OutgoingMessage(to: to, cc: cc, bcc: bcc, subject: subject, text: text, html: html,
                                                attachments: attachments, inReplyTo: inReplyTo, references: references)).base64URLEncodedString()
        return try await api.sendRaw(raw, threadId: threadId)   // A-001: don't write to store; next sync reconciles
    }

    /// Reply context computed from the parent message's headers, for callers (e.g. the app-target
    /// compose UI) that need editable To/Cc before sending rather than an immediate `reply`/`replyAll`.
    public struct ReplyContext: Sendable, Equatable {
        public let to: String, cc: String, subject: String
        public let inReplyTo: String?
        public let references: [String]
        public let threadId: String?
        public init(to: String, cc: String, subject: String, inReplyTo: String?, references: [String], threadId: String?) {
            self.to = to; self.cc = cc; self.subject = subject
            self.inReplyTo = inReplyTo; self.references = references; self.threadId = threadId
        }
    }

    public func replyContext(toMessageID parentID: String, all: Bool, selfAddresses: Set<String>) async throws -> ReplyContext {
        // Stored headers first (app/reply-headers-design.md): mail synced since they were kept answers
        // with no Gmail call. Scoped to this composer's account; NULL `messageIdHeader` = never captured.
        if let m = try await store.message(id: parentID, accountId: accountId), let messageId = m.messageIdHeader {
            var h: [String: String] = [:]
            h["message-id"] = messageId; h["references"] = m.referencesHeader
            h["reply-to"] = m.replyToHeader; h["subject"] = m.subject
            h["from"] = m.sender; h["to"] = m.toRecipients; h["cc"] = m.cc
            return Self.replyContext(headers: h, threadId: m.threadId, all: all, selfAddresses: selfAddresses)
        }
        // To and Cc for a plain reply too (GRE-518 item 6): a reply to your own sent message goes to
        // its recipients, so they have to be read whichever kind of reply this is.
        let names = ["Message-ID", "References", "Subject", "From", "Reply-To", "To", "Cc"]
        let meta = try await api.messageHeaders(id: parentID, headers: names)
        return Self.replyContext(headers: Self.headerMap(meta), threadId: meta.threadId, all: all, selfAddresses: selfAddresses)
    }

    /// The one place a reply's context is built from headers, stored or Gmail's, so the two can never
    /// disagree. `headers` keys are lowercased header names. An EMPTY value counts as absent (review,
    /// 2026-09-30): a literal empty "Reply-To:" used to address the reply to nobody, and an empty
    /// "Message-ID:" to send an empty In-Reply-To.
    static func replyContext(headers raw: [String: String], threadId: String?, all: Bool,
                             selfAddresses: Set<String>) -> ReplyContext {
        let h = raw.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
        let parentMsgID = h["message-id"]
        let references = Self.messageIDs(in: h["references"]) + (parentMsgID.map { [$0] } ?? [])
        let r = Self.replyRecipients(all: all, from: h["from"], replyTo: h["reply-to"], to: h["to"],
                                     cc: h["cc"], selfAddresses: selfAddresses)
        // The sender's header as written when answering someone else ("Name <email>", Reply-To
        // honoured), exactly as before; the formatted recipients when re-addressing your own message.
        let toRaw = r.rewrote ? AddressParser.format(r.to) : (h["reply-to"] ?? h["from"] ?? "")
        let ccRaw = r.cc.map(\.email).joined(separator: ", ")   // deduped, self-excluded (addr-specs)
        return ReplyContext(to: toRaw, cc: ccRaw, subject: Self.replySubject(h["subject"] ?? ""),
                            inReplyTo: parentMsgID, references: references, threadId: threadId)
    }

    /// A message's OWN threading headers, In-Reply-To and References, as Gmail holds them (GRE-512
    /// Task 6). For a reopened draft: `updateDraft` REPLACES Gmail's whole copy, so a flush that did
    /// not re-supply these would turn a reply draft into a new conversation. The same
    /// `messageHeaders` read `replyContext` makes, asking for two headers instead of seven, on this
    /// composer's own account's credentials. `inReplyTo` is nil and `references` empty when absent.
    public func threadingHeaders(ofMessageID id: String) async throws -> (inReplyTo: String?, references: [String]) {
        let h = Self.headerMap(try await api.messageHeaders(id: id, headers: ["In-Reply-To", "References"]))
        let inReplyTo = h["in-reply-to"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (inReplyTo?.isEmpty == false ? inReplyTo : nil, Self.messageIDs(in: h["references"]))
    }

    /// Header name (lowercased) to value, first occurrence wins. The one reading of a
    /// `messageHeaders` response every method here shares.
    static func headerMap(_ meta: GmailMessageMeta) -> [String: String] {
        Dictionary((meta.payload?.headers ?? []).map { ($0.name.lowercased(), $0.value) },
                   uniquingKeysWith: { a, _ in a })
    }

    /// The message ids in a References header, split on any whitespace, so a value that still carries
    /// its folding (`\r\n `) splits the same as one that does not.
    static func messageIDs(in references: String?) -> [String] {
        (references ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
    }

    public func reply(toMessageID parentID: String, text: String? = nil, html: String? = nil,
                      attachments: [OutgoingAttachment] = []) async throws -> SentMessage {
        let meta = try await api.messageHeaders(id: parentID, headers: ["Message-ID", "References", "Subject", "From", "Reply-To"])
        let h = Self.headerMap(meta)
        let parentMsgID = h["message-id"]
        let references = Self.messageIDs(in: h["references"]) + (parentMsgID.map { [$0] } ?? [])
        let to = (h["reply-to"] ?? h["from"]).map { [$0] } ?? []
        let msg = OutgoingMessage(to: to, subject: Self.replySubject(h["subject"] ?? ""),
                                  text: text, html: html, attachments: attachments,
                                  inReplyTo: parentMsgID, references: references)
        return try await api.sendRaw(builder.build(msg).base64URLEncodedString(), threadId: meta.threadId)
    }

    /// `inReplyTo`/`references` (GRE-512 Task 6): a reply's FIRST autosave carries its threading
    /// headers, the same as every later `updateDraft` of it, so a reply draft that is closed and
    /// reopened can still be read back as a reply. A new message or a forward passes neither.
    public func saveDraft(to: [String], cc: [String] = [], bcc: [String] = [], subject: String,
                          text: String? = nil, html: String? = nil,
                          attachments: [OutgoingAttachment] = [], threadId: String? = nil,
                          from: String? = nil, inReplyTo: String? = nil,
                          references: [String] = []) async throws -> DraftRef {
        let raw = builder.build(OutgoingMessage(to: to, cc: cc, bcc: bcc, subject: subject,
                                                text: text, html: html, attachments: attachments,
                                                inReplyTo: inReplyTo, references: references,
                                                from: from)).base64URLEncodedString()
        let ref = try await api.createDraft(raw, threadId: threadId)
        // The message row FIRST: `draft.messageId` is an FK to `message(id)`, which is why this used
        // to be stored as nil.
        try await placeLocally(ref, to: to, cc: cc, bcc: bcc, subject: subject, text: text,
                               html: html, hasAttachments: !attachments.isEmpty, threadId: threadId,
                               from: from)
        try await store.upsertDraft(Draft(id: ref.draftId, messageId: ref.messageId,
                                          threadId: ref.threadId ?? threadId, accountId: accountId))
        return ref
    }

    public func sendDraft(id: String) async throws -> SentMessage {
        let sent = try await api.sendDraft(id: id)
        // This composer's own account (GRE-512): the draft row it deletes lives under the account it
        // was built for, since `placeLocally` filed it there too.
        try await store.deleteDraft(id: id, accountId: accountId)
        return sent
    }

    /// `inReplyTo`/`references` (GRE-512 Task 5): a reply's autosaved draft is now SENT as itself
    /// (`drafts.send`), so the write just before that send must carry the threading headers a
    /// create-and-send (`SendOutbox.enqueueContent`) would have put on it, or the recipient's client
    /// sees a new conversation. Since Task 6 every autosave of a reply, and of a reopened reply draft,
    /// passes them too: this call replaces Gmail's whole copy, headers included.
    public func updateDraft(id: String, to: [String], cc: [String] = [], bcc: [String] = [], subject: String,
                            text: String? = nil, html: String? = nil,
                            attachments: [OutgoingAttachment] = [], threadId: String? = nil,
                            from: String? = nil, inReplyTo: String? = nil,
                            references: [String] = []) async throws -> DraftRef {
        let raw = builder.build(OutgoingMessage(to: to, cc: cc, bcc: bcc, subject: subject,
                                                text: text, html: html, attachments: attachments,
                                                inReplyTo: inReplyTo, references: references,
                                                from: from)).base64URLEncodedString()
        let ref = try await api.updateDraft(id: id, raw, threadId: threadId)
        // Gmail REPLACES the draft's message on update, so this is a new id each time, and Gmail
        // deletes the message it replaced. The local copy does the same (live, 2026-10-16): leaving
        // the old row for the next ingest to remove listed one copy per autosave, several drafts in
        // one thread, until a sync came round. Read BEFORE the draft row is repointed below.
        let replaced = try await store.draft(id: id, accountId: accountId)?.messageId
        // From the default address the request names no sender, so the new copy keeps the one the copy
        // it replaces had (live check, 2026-11-04: the pane showed "?" for the user's own draft until a
        // sync). Only this account's own address: after an alias, back on the default, it is not that.
        let sender = from == nil ? try await ownSender(ofMessage: replaced) : from
        // Message row first, for the FK (see `saveDraft`).
        try await placeLocally(ref, to: to, cc: cc, bcc: bcc, subject: subject, text: text,
                               html: html, hasAttachments: !attachments.isEmpty, threadId: threadId,
                               from: sender)
        try await store.upsertDraft(Draft(id: ref.draftId, messageId: ref.messageId,
                                          threadId: ref.threadId ?? threadId, accountId: accountId))
        // Only once the new copy is in place, and only when Gmail named a different one: a response
        // without a message id placed nothing, and deleting then would leave no copy at all.
        if let replaced, let current = ref.messageId, replaced != current {
            try await store.deleteMessages(ids: [replaced], accountId: accountId)
        }
        return ref
    }

    /// Put a just-saved draft into the local store so it appears AT ONCE (founder-reported
    /// 2026-09-22: a saved draft took ten to thirty seconds to show up, and looked like it had
    /// vanished in the meantime).
    ///
    /// The delay was structural, not slow: a draft is created SERVER-side, and the local store only
    /// learned about it when the next delta ingested it, which is up to 15s focused. This is the
    /// optimistic write that GRE-280a deferred as "optimistic draft-in-list", and it is the same
    /// shape as optimistic triage: write what we know, let the authoritative ingest correct it.
    ///
    /// It writes only what is certain from the request and the response, and `from` is now one of
    /// those things. It is still nil for a send from the account's own default address, because that
    /// is what the request carried and resolving it would cost a `/profile` round trip on every
    /// autosave; the sync fills it in within one tick, and a nil sender is dropped from a thread's
    /// participant list rather than claiming one.
    ///
    /// **Writing it is load-bearing for the alias picker (GRE-199).** `ComposeModel` recovers a
    /// reopened draft's From from this row. While it was always nil, a draft saved from an alias and
    /// reopened before the next poll ingested it came back on the primary, and the first autosave —
    /// `updateDraft` REPLACES Gmail's copy — erased the alias from the server too, after which
    /// nothing could restore it. Up to 15s focused, 60s unfocused, which is the whole window in which
    /// a person actually reopens a draft they just saved.
    private func placeLocally(_ ref: DraftRef, to: [String], cc: [String], bcc: [String],
                              subject: String, text: String?, html: String?,
                              hasAttachments: Bool, threadId: String?, from: String?) async throws {
        guard let messageID = ref.messageId, let threadID = ref.threadId ?? threadId else { return }
        // FK order: thread, then label, then message, then the join row. Every construction below
        // names `accountId` explicitly (GRE-512): `Thread`, `Label` and `Message` all default their own
        // `accountId` to `Account.migratedID`, so leaving it off here would silently file a second
        // account's optimistic draft under the first account no matter what this composer was built for.
        try await store.upsertThreads([Thread(id: threadID, accountId: accountId)])
        // Inserted only if absent. A blind upsert would rewrite a synced label's name and colour,
        // which is what the sidebar renders.
        //
        // This composer's own account (GRE-512): every row it writes locally lands under the account
        // it was built for, not a hardcoded one.
        if !(try await store.labelIDs(accountId: accountId)).contains("DRAFT") {
            try await store.upsertLabels([Label(id: "DRAFT", name: "DRAFT", type: "system", accountId: accountId)])
        }
        // The message and its DRAFT label in ONE write (GRE-578 review M5): written apart, a reader in
        // between saw a draft with no DRAFT label, and Spotlight indexed it until the label arrived.
        // This composer's own account (GRE-512) on both: `MessageLabel.accountId` has no default
        // (GRE-205 Task 8), so it must be named explicitly.
        try await store.upsertMessages([Message(
            id: messageID, threadId: threadID, sender: from,
            toRecipients: to.joined(separator: ", "),
            cc: cc.isEmpty ? nil : cc.joined(separator: ", "),
            bcc: bcc.isEmpty ? nil : bcc.joined(separator: ", "),
            subject: subject, snippet: Self.snippet(text: text, html: html),
            internalDate: Date(), hasAttachments: hasAttachments, accountId: accountId)],
            labels: [MessageLabel(messageId: messageID, labelId: "DRAFT", accountId: accountId)])
        // And the body this save just sent (2026-10-16), so the draft renders at once rather than
        // empty, and the reading pane, which downloads the body of any message that arrives in the
        // open conversation, does not ask Gmail for it after every autosave. Not with attachments or
        // `cid:` images: those reach the store only through a download, which this would suppress.
        let embedsImages = html?.range(of: "cid:", options: .caseInsensitive) != nil
        if !hasAttachments, !embedsImages {
            try await store.setBody(MessageBody(messageId: messageID, html: html, plain: text,
                                                inlineImagesCheckedAt: Date(), accountId: accountId),
                                    messageID: messageID)
        }
    }

    /// A first line for the list row. Plain text if there is any; otherwise nothing, because
    /// stripping tags well enough to preview HTML is the sanitizer's job and not worth doing badly
    /// for a row the sync replaces within seconds.
    static func snippet(text: String?, html: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
        else { return nil }
        return String(text.prefix(200))
    }

    /// The message a draft holds in Gmail right now (GRE-198): compared with the one this app last
    /// wrote, it says whether the draft was changed elsewhere.
    public func draftMessageID(ofDraft id: String) async throws -> String? {
        try await api.draftMessageID(id: id)
    }

    /// Gmail's newer copy of a draft, brought into the store so it can be opened (GRE-198, "Use Gmail's
    /// version"): its message through the sync's own ingest (headers, labels and the pending-mutation
    /// guard), the draft row pointed at it, and the copy it replaced removed, as `updateDraft` does for
    /// a write of our own. Gmail deleted that copy when it made the new one.
    public func adoptDraftVersion(draftId: String, messageID: String) async throws {
        let replaced = try await store.draft(id: draftId, accountId: accountId)?.messageId
        try await SyncEngine(api: api, store: store, accountId: accountId).ingestMessages(ids: [messageID])
        guard let message = try await store.message(id: messageID, accountId: accountId) else {
            throw DraftVersionMissing()
        }
        try await store.upsertDraft(Draft(id: draftId, messageId: messageID, threadId: message.threadId,
                                          accountId: accountId))
        if let replaced, replaced != messageID {
            try await store.deleteMessages(ids: [replaced], accountId: accountId)
        }
    }

    /// A copy of draft `draftId` that Gmail has deleted (GRE-198, Keep Mine: a write replaces the
    /// draft's message, and Gmail deletes the one it replaced), removed from the store. A sync may have
    /// brought it in, and it was listed beside the window's copy until the next sync removed it. Never
    /// the message the draft row holds, and only in this composer's own account.
    public func dropReplacedDraftCopy(messageID: String, draftId: String) async throws {
        let current = try await store.draft(id: draftId, accountId: accountId)?.messageId
        guard current != messageID else { return }
        // Its sender, when this account's own, goes to the draft's copy if that has none yet (written
        // here from the default address), so the pane does not show "?" until a sync.
        if let current, var mine = try await store.message(id: current, accountId: accountId), mine.sender == nil,
           let theirs = try await ownSender(ofMessage: messageID) {
            mine.sender = theirs
            try await store.upsertMessages([mine])
        }
        try await store.deleteMessages(ids: [messageID], accountId: accountId)
    }

    /// A local message's sender when it is this account's own address (any display name), else nil.
    private func ownSender(ofMessage id: String?) async throws -> String? {
        guard let id, let sender = try await store.message(id: id, accountId: accountId)?.sender,
              let own = try await store.account(id: accountId)?.email else { return nil }
        let address = sender.split(separator: "<").last.map { $0.split(separator: ">").first.map(String.init) ?? String($0) } ?? sender
        return address.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(own) == .orderedSame ? sender : nil
    }

    /// Gmail's newer copy of a draft did not arrive in the store (gone again, or a failed ingest).
    public struct DraftVersionMissing: Error {}

    public func deleteDraft(id: String) async throws {
        try await api.deleteDraft(id: id)
        // `drafts.delete` deletes the draft's MESSAGE permanently, so the local copy removes it too
        // (live, 2026-10-16: Don't Save left the discarded draft listed until the next sync). Only the
        // message THIS draft row names, in this composer's own account (GRE-512); a draft never
        // placed locally has no row, and the next ingest removes its message as before.
        let message = try await store.draft(id: id, accountId: accountId)?.messageId
        try await store.deleteDraft(id: id, accountId: accountId)
        if let message { try await store.deleteMessages(ids: [message], accountId: accountId) }
    }

    /// This account's Gmail draft ids: `api` is already this composer's own account's credentials
    /// (GRE-512), so the listing itself never reaches another account's drafts.
    public func draftID(forMessageID msgID: String) async throws -> String? {
        try await api.listDrafts().first { $0.messageId == msgID }?.draftId
    }

    static func replySubject(_ subject: String) -> String {
        subject.lowercased().hasPrefix("re:") ? subject : "Re: \(subject)"
    }

    static func forwardSubject(_ s: String) -> String {
        let l = s.lowercased()
        return (l.hasPrefix("fwd:") || l.hasPrefix("fw:")) ? s : "Fwd: \(s)"
    }

    /// Addr-specs from a header value, via the RFC 5322-aware `AddressParser` (splits on top-level
    /// commas only, so a quoted display name containing a comma is not mis-split). Replaces the old
    /// naive `String.split(separator: ",")`.
    static func addresses(in headerValue: String) -> [String] {
        AddressParser.emails(headerValue)
    }

    /// Who a reply goes to, by Gmail's rules (GRE-518 item 6; founder, 2026-09-28: "i want gmail's
    /// behavior").
    ///
    /// - **None of your own addresses** is ever a recipient. `selfAddresses` is every address of the
    ///   sending account, aliases included; it used to be one address, so an alias of yours on the
    ///   thread stayed on the reply.
    /// - **A reply to a message you sent** goes to the people you sent it to, not back to you, for a
    ///   plain reply and reply-all alike. "You sent it" means every Reply-To/From address is yours,
    ///   which includes a message sent from one of your aliases. A note to yourself, with nobody else
    ///   on it, still answers you rather than nobody.
    /// - Otherwise the reply goes to Reply-To, else From, minus your own addresses (a Reply-To naming you
    ///   and someone else answers only them: review 2026-09-28, C3a); reply-all adds the rest of To and
    ///   Cc as Cc.
    ///
    /// Case-insensitive and deduplicated throughout. Addresses keep their display names, so a caller
    /// can format them or take `.email`. `rewrote` says `to` is NOT the sender header as written (your
    /// own message re-addressed, or yourself dropped from it), which is when a caller must format `to`
    /// rather than quote the header.
    static func replyRecipients(all: Bool, from: String?, replyTo: String?, to: String?, cc: String?,
                                selfAddresses: Set<String>) -> (to: [EmailAddress], cc: [EmailAddress], rewrote: Bool) {
        let mine = Set(selfAddresses.map { $0.lowercased() })
        func isMine(_ a: EmailAddress) -> Bool { mine.contains(a.email.lowercased()) }
        let senders = AddressParser.parse(replyTo ?? from ?? "")
        let originalTo = AddressParser.parse(to ?? "")
        let originalCc = AddressParser.parse(cc ?? "")

        var seen = Set<String>()
        func unique(_ list: [EmailAddress]) -> [EmailAddress] {
            list.filter { !isMine($0) && seen.insert($0.email.lowercased()).inserted }
        }

        let sentByMe = !senders.isEmpty && senders.allSatisfy(isMine)
        let toList: [EmailAddress]
        if sentByMe {
            let others = unique(originalTo)
            // A note to yourself: answer yourself rather than address the reply to nobody.
            toList = others.isEmpty ? Array(senders.prefix(1)) : others
            if others.isEmpty { seen.insert(senders[0].email.lowercased()) }
        } else {
            // Not sent by you, so someone else is here; you come out of it all the same.
            toList = senders.filter { !isMine($0) }
            for s in senders { seen.insert(s.email.lowercased()) }
        }
        let rewrote = sentByMe || toList.count != senders.count
        guard all else { return (toList, [], rewrote) }
        let ccList = sentByMe ? unique(originalCc) : unique(originalTo + originalCc)
        return (toList, ccList, rewrote)
    }

    public func replyAll(toMessageID parentID: String, selfAddresses: Set<String>,
                         text: String? = nil, html: String? = nil,
                         attachments: [OutgoingAttachment] = []) async throws -> SentMessage {
        let meta = try await api.messageHeaders(id: parentID,
            headers: ["Message-ID", "References", "Subject", "From", "Reply-To", "To", "Cc"])
        let h = Self.headerMap(meta)
        let parentMsgID = h["message-id"]
        let references = Self.messageIDs(in: h["references"]) + (parentMsgID.map { [$0] } ?? [])
        let r = Self.replyRecipients(all: true, from: h["from"], replyTo: h["reply-to"],
                                     to: h["to"], cc: h["cc"], selfAddresses: selfAddresses)
        let msg = OutgoingMessage(to: r.to.map(\.email), cc: r.cc.map(\.email),
                                  subject: Self.replySubject(h["subject"] ?? ""),
                                  text: text, html: html, attachments: attachments,
                                  inReplyTo: parentMsgID, references: references)
        return try await api.sendRaw(builder.build(msg).base64URLEncodedString(), threadId: meta.threadId)
    }

    public func forward(originalSubject: String, to: [String], cc: [String] = [], bcc: [String] = [],
                        text: String? = nil, html: String? = nil,
                        attachments: [OutgoingAttachment] = []) async throws -> SentMessage {
        let raw = builder.build(OutgoingMessage(to: to, cc: cc, bcc: bcc,
                                                subject: Self.forwardSubject(originalSubject),
                                                text: text, html: html, attachments: attachments)
        ).base64URLEncodedString()
        return try await api.sendRaw(raw, threadId: nil)   // forward starts a new thread
    }
}

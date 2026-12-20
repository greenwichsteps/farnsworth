import AppKit
import UniformTypeIdentifiers
import MailStore
import os

@MainActor
@Observable
public final class ComposeModel {
    public enum Intent: Sendable, Equatable {
        /// `new(to:accountId:)` carries a recipient so New Message from a sender's own menu can address
        /// itself (GRE-480); empty for the ordinary compose entry points. Its `accountId` is the account
        /// the message starts out sending from (GRE-512): the viewed account, per
        /// `MailboxCoordinator.newMessageDefaultAccount`, or the account of the message whose address
        /// token asked for it.
        ///
        /// Every other case names an EXISTING message, and carries its account alongside its bare id
        /// (fix round 1 on GRE-205 Task 8). It used to carry only the id, on the reasoning that no
        /// surface constructing one had an account to hand; `MailboxActionAvailability.newestMessageAccountId`
        /// and `ReadingMessage.accountId` prove that reasoning wrong; every construction site already
        /// has the message in hand; the account was only ever one property away. Before this, `prefill`
        /// resolved the bare id by scanning every account the store knew and taking the first match,
        /// which is exactly the kind of guess this whole slice exists to close, and it read wrong on a
        /// genuine collision (`testAReplyToASecondAccountsMessageArchivesThatAccountsThreadOnly`, which
        /// replies to a SECOND account's message, is what would have caught the same defect if the
        /// fixture had used a colliding id instead of a merely reachable second account).
        ///
        /// `seed` is a `mailto:` link's Cc, Bcc, subject and body (founder, 2026-09-29), empty for
        /// every other entry point. Defaulted so `.new(to:accountId:)` still reads as it always did.
        case new(to: String, accountId: String, seed: ComposeSeed = ComposeSeed()), reply(parentID: String, accountId: String), replyAll(parentID: String, accountId: String),
             forward(parentID: String, accountId: String), editDraft(messageID: String, accountId: String)
        /// Forward the original as a `.eml` attachment rather than quoted into the body.
        ///
        /// The difference is fidelity: a quoted forward is our rendering of the message, and an
        /// attached one IS the message, headers and all. That is what makes it the right way to
        /// hand something to a person who needs to inspect it rather than read it.
        case forwardAsAttachment(parentID: String, accountId: String)
    }
    // `.sent` is kept in the enum even though `send()` no longer produces it (the send is now
    // handed to the durable outbox and completes asynchronously): the enum is matched only by
    // `==`, never an exhaustive switch, so leaving the case in place avoids touching unrelated
    // code while `.queued` becomes the new terminal state for a successful `send()`.
    public enum SendState: Equatable, Sendable { case editing, sending, sent, queued, failed(String) }

    public var to = ""
    public var cc = ""
    public var bcc = ""
    public var subject = ""
    public var body = NSAttributedString(string: "")
    public private(set) var attachments: [ComposeAttachment] = []
    public private(set) var sendState: SendState = .editing
    public private(set) var draftId: String?
    /// This window's draft for `ComposeWindowPresenter` (one window per draft), once it has one.
    public var draftWindowKey: String? { draftId.map { Self.draftWindowKey(accountId: sendingAccountId, draftId: $0) } }
    public nonisolated static func draftWindowKey(accountId: String, draftId: String) -> String { "\(accountId)/\(draftId)" }
    /// Why this reopened draft cannot be edited, shown in its banner, or nil when it can (GRE-545).
    /// Every write of a draft replaces Gmail's whole copy, so a draft is editable only once every one of
    /// its attachments is loaded to be written back with it; otherwise it is sent as Gmail holds it.
    public private(set) var readOnlyDraftNotice: String?
    public var isReadOnlyDraft: Bool { readOnlyDraftNotice != nil }
    static let attachmentsUnavailableNotice =
        "This draft's attachments couldn't be downloaded, and editing without them would remove them, so the draft is locked. Close it and open it again to retry, or send it as is."
    static let photosUnavailableNotice =
        "This draft's photos couldn't be downloaded, and editing without them would remove them, so the draft is locked. Close it and open it again to retry, or send it as is."
    /// Why this compose cannot save or send its draft at all, or nil (GRE-512 final review, C2).
    ///
    /// Set for a reopened draft whose Gmail draft id could not be resolved: saving it would mean
    /// CREATING a second draft, and sending that would leave the original behind, a live copy of a
    /// message that has already gone out. So nothing is created; the window says so and keeps the
    /// text on screen for the user to copy. Cleared when a later retry does resolve the id.
    ///
    /// Also set, to `draftSaveFailedMessage`, when a draft write fails (GRE-518 item 2), which used to
    /// be swallowed. Cleared by the next write that lands. Display only: Send decides from `draftId`.
    public private(set) var draftSaveError: String?
    /// Gmail's copy of this draft changed elsewhere while this window had it open (GRE-198; founder,
    /// 2026-11-03, option A), or nil. Found before each write (`gmailChangedDraft`), since Gmail gives a
    /// draft a new message id on every write from any client. While set, nothing here writes to that
    /// draft: autosave and Save stop, and Send and Don't Save leave it alone, until `keepMine` or
    /// `useGmailVersion`. A window closed before either keeps both (`keepConflictedEditsApart`).
    public private(set) var draftConflict: DraftConflict?
    public struct DraftConflict: Equatable, Sendable { public let gmailMessageID: String }
    static let draftConflictMessage = "This draft was changed in Gmail while open here."
    static let draftConflictSendMessage = "This draft was changed in Gmail while open here. "
        + "Choose which version to keep, then send."
    static let draftConflictMoveMessage = "This draft was changed in Gmail while open here. "
        + "Choose which version to keep before changing where it sends from."
    /// Use Gmail's Version did not load, or nil.
    public private(set) var draftConflictError: String?
    static let gmailVersionFailedMessage = "Couldn't load Gmail's version. Try again."
    /// The message id this window's last write left in Gmail, or the reopened draft's own (GRE-198):
    /// what `gmailCopy` compares Gmail's answer with. Nil when unknown, which is never a conflict.
    private var writtenMessageID: String?
    /// Keep Mine: the next save writes even when the screen matches the last write, since Gmail no
    /// longer holds that write.
    private var rewriteAfterConflict = false
    /// Set by Use Gmail's Version: the window reopens as this, on Gmail's copy (`ComposeSheetHost`).
    public private(set) var reopenAs: Intent?
    /// This model gave its window over to `reopenAs`: its close saves nothing.
    private var handedOff = false
    /// A non-blocking line for an older copy of this message that could not be deleted from Drafts
    /// (GRE-512 final review, C4), or nil. Never a send failure: the message itself is fine; what is
    /// left over is a stray draft, which is retried (`retryPendingDraftDeletes`) before a send, after
    /// one, and when the window closes.
    public private(set) var draftCleanupNotice: String?
    /// A From change to another account that did not happen (GRE-518 item 4), or nil. Its own line, not
    /// `sendState`: it used to be `.failed`, which read as a send failure for a message nobody had
    /// sent. The draft, the account and the picker's choice are all left as they were, so the notice
    /// says where the message still sends from. Cleared by the next move that lands.
    public private(set) var moveNotice: String?
    /// The reply's or forward's original could not be downloaded (review 3-compose-send #1), or nil.
    /// Its body was never fetched (a row right-clicked without opening it, or Forward pressed before
    /// the open's fetch landed) and the fetch at compose open failed too, so the quote is empty and a
    /// forward carries none of the original's files. Said, never silent: such a forward used to look
    /// ready to send.
    public private(set) var originalUnavailableNotice: String?
    static let forwardOriginalUnavailableNotice = "Couldn't download the original message, so this forward "
        + "doesn't include its text or attachments. Close this window and forward it again once you're online."
    static let replyOriginalUnavailableNotice = "Couldn't download the original message, so it isn't quoted here."
    /// Drafts this compose meant to delete and could not, each with the account it lives in (C4).
    /// A delete used to be `try?` and forgotten, which is how a failed one left a live copy of a sent
    /// message sitting in Drafts with nothing ever trying again.
    private var pendingDraftDeletes: [(draftId: String, accountId: String)] = []
    static let draftNotFoundMessage = "Couldn't find this draft in Gmail, so it can't be saved or sent "
        + "from here. Your text is still in this window: copy it into a new message."
    /// A draft write Gmail did not accept (GRE-518 item 2): offline, a 5xx. Unlike `draftNotFoundMessage`
    /// it is transient, and the next save that lands clears it.
    /// Worded by what closing would cost (founder, 2026-11-05): the whole draft when Gmail holds no
    /// copy of it, only the latest edits when an earlier save landed.
    static let draftSaveFailedMessage = "Farnsworth could not save this draft to Gmail. This draft will be lost if closed."
    static let draftChangesSaveFailedMessage = "Farnsworth could not save your latest changes to Gmail. "
        + "They will be lost if closed."
    static let draftCleanupMessage = "Couldn't remove an older copy of this message from Drafts. "
        + "If it is still listed there, delete it by hand."
    /// How many times a reopened draft's id is asked for before giving up (C2): the first try plus two
    /// retries, for a transient network failure or a listing that has not caught up yet.
    static let draftResolveAttempts = 3

    private var parentThreadId: String?
    /// The threading headers every write of this message carries (`threadingHeaders`). For a reply,
    /// the parent's, from `replyContext` at compose open. For a reopened draft, the draft's OWN, read
    /// back from Gmail in `prefill` (GRE-512 Task 6): a draft of a reply carries them, a draft of a new
    /// message or a forward does not, and every write of it replaces Gmail's whole copy.
    private var replyInReplyTo: String?
    private var replyReferences: [String] = []
    private var replyThreadId: String?
    /// Which account `parentThreadId`/`replyThreadId` belong to (GRE-205 bare-id scoping), read off the
    /// same fetched message that sets them. Reply is reachable from any open conversation, so this is
    /// not necessarily the migrated account: Send and Archive must archive the SECOND account's thread
    /// when that is the one being replied to, not whichever account Compose happens to default to.
    private var replyTargetAccountId: String?
    private var isSavingDraft = false
    /// Bumped after every SUCCESSFUL draft write. The compose sheet watches it and asks the
    /// coordinator to re-query, the same contract `sendState == .queued` already uses for send.
    ///
    /// The draft is written to the store by the foundation `Composer` the moment it is saved, but
    /// nothing told the LIST that, so the row still waited for a sync tick and the founder still
    /// measured five or six seconds (2026-09-22). A counter rather than a Bool: two saves in a row
    /// must both fire, and a Bool would only change once.
    public private(set) var draftWrites = 0
    private(set) var autosaveTask: Task<Void, Never>?
    /// The autosave debounce. Injectable so a test can await a real scheduled save instead of sleeping
    /// for two seconds; nothing in production changes it.
    var autosaveDelay: Duration = .seconds(2)
    /// The debounce while the draft holds attachments (GRE-535; founder, 2026-11-02, option a).
    /// Gmail's drafts.update replaces the whole message, so every autosave re-uploads every file's
    /// bytes, and at 2 s that is a full upload per pause in typing. 30 s bounds it at the cost of up to
    /// 30 s of typing on a crash, which the founder accepted; close and Save Draft still write at once,
    /// since neither goes through this timer. Injectable for the same reason as `autosaveDelay`.
    var attachmentAutosaveDelay: Duration = .seconds(30)
    /// The delay the most recent `scheduleAutosave` armed, so a test can assert the 30 s choice without
    /// sleeping it out. Nil until something schedules.
    private(set) var scheduledAutosaveDelay: Duration?
    private var isEditingExistingDraft: Bool { if case .editDraft = intent { return true }; return false }

    /// The thread this reply belongs to, when there is one and the user chose Send and Archive.
    ///
    /// Set only at `.queued`, and read by the compose sheet's host, which owns the archive: the model
    /// holds no coordinator and archiving is a triage action, not a compose one. Nil on every other
    /// path, so the host archives exactly when the user asked and never as a side effect of sending.
    public private(set) var archiveOnSendThreadID: String?
    /// Which account `archiveOnSendThreadID` belongs to (GRE-205 bare-id scoping), set in the same
    /// assignment so the two can never disagree. The host cannot archive correctly from the thread id
    /// alone: a reply is reachable from any open conversation, so the thread being archived may be the
    /// second account's, and archiving it as the migrated account would silently miss or, on a
    /// colliding id, hit the wrong account's thread.
    public private(set) var archiveOnSendAccountID: String?
    /// The outbox entry this compose queued, once it has queued one. The handle Undo Send needs.
    public private(set) var queuedEntryID: String?
    /// How long this send is held for, so the host knows how long to offer Undo. Zero when the
    /// setting is off, which is also what makes "offer Undo" a single test rather than two.
    public private(set) var queuedHoldSeconds: Double = 0
    /// Whether Send and Archive applies to this compose at all. A reply has a thread to archive and
    /// a new message does not, which is also where another Mac mail app draws the line.
    ///
    /// A forward is deliberately excluded even though it has a parent: forwarding is not replying,
    /// and archiving the original because you passed it on is a different intention.
    public var canSendAndArchive: Bool { archiveTarget != nil }

    /// The canonical From for a snapshot's address, so a revert writes the address the draft had
    /// rather than the one the user was about to switch to.
    private static func formatted(_ email: String?, in identities: [SendAsIdentity]) -> String? {
        guard let email, let identity = identities.first(where: { $0.email == email }),
              !identity.isPrimary else { return nil }
        guard let name = identity.displayName, !name.isEmpty else { return identity.email }
        return AddressParser.format([EmailAddress(name: name, email: identity.email)])
    }

    /// The From header this message goes out with, or nil to let Gmail fill in the account's own.
    ///
    /// Nil for the primary on purpose: every send before the picker existed carried no From, Gmail
    /// filled it, and nothing about that needed changing. Emitting one for the primary would put a
    /// new header on every message in the app to no end.
    ///
    /// Canonicalised through `AddressParser.format`, which quotes a display name containing a comma.
    /// `MIMEBuilder` deliberately does not: unquoted, `Wang, Lee <lee@x.com>` parses as two senders.
    ///
    /// `identities.contains(identity)` (fix round 1, I2) is the backstop: `selectedIdentity` and
    /// `identities` are two facts that must always agree on which account they belong to, and every
    /// place that moves one moves the other in the same statement. If they were ever to disagree
    /// regardless, this is what stops the mismatch from reaching a Gmail `From` header -- it is treated
    /// exactly like no identity being selected at all, which is the safe, do-nothing answer.
    ///
    /// The primary is written out after all when another address is Gmail's default (review
    /// 3-compose-send #2): with no From, Gmail may fill in that default rather than the address the
    /// window showed.
    private var outgoingFrom: String? {
        // No address list to choose from (review 3-compose-send #3): a reopened draft keeps the From
        // it was written with, verbatim; anything else waits (Send refuses until it is known).
        if identitiesUnavailable, selectedIdentity == nil { return draftFromHeader }
        guard let identity = selectedIdentity, identities.contains(identity) else { return nil }
        if identity.isPrimary, !identities.contains(where: { $0.isDefault && !$0.isPrimary }) { return nil }
        guard let name = identity.displayName, !name.isEmpty else { return identity.email }
        return AddressParser.format([EmailAddress(name: name, email: identity.email)])
    }

    /// Reads the sending account's From addresses again when they could not be read at open (review
    /// 3-compose-send #3), and starts from the address an ordinary open would have: a reopened draft's
    /// own, a reply's alias, else Gmail's default. A From the user has since picked is left alone.
    func reloadIdentitiesIfUnavailable() async {
        guard identitiesUnavailable else { return }
        let account = sendingAccountId
        guard let loaded = try? await sendAs.addresses(accountId: account),
              identitiesUnavailable, account == sendingAccountId else { return }
        identitiesUnavailable = false
        identityRetryTask?.cancel()
        identities = loaded
        if let own = identityGroups.firstIndex(where: { $0.accountId == account }) {
            identityGroups[own].identities = loaded
        }
        guard selectedIdentity == nil else { return }
        let start: SendAsIdentity? = {
            if case .editDraft = intent { return draftFromHeader.flatMap { Self.identity(matching: $0, in: loaded) } }
            if let replyAddressed { return SignatureChoice.replyIdentity(in: loaded, addresses: replyAddressed) }
            return SignatureChoice.identity(in: loaded)
        }()
        guard let start else { return }
        selectedIdentity = start
        signatureHTML = SignatureChoice.usable(start.signatureHTML)
        if case .editDraft = intent {} else {
            includeSignature = signatureRule(for: start.email).includesSignature(isReply: Self.isReply(intent))
        }
        // The address an ordinary open would have started from is not an edit.
        prefilled.fromEmail = start.email
    }

    /// Retries the read a few times in the background while the window is open, so Send is ready
    /// again soon after the network is, without the user having to press it first.
    private func scheduleIdentityRetry() {
        identityRetryTask?.cancel()
        identityRetryTask = Task { [weak self] in
            for delay in [3.0, 10.0, 30.0, 60.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.identitiesUnavailable else { return }
                await self.reloadIdentitiesIfUnavailable()
            }
        }
    }

    /// The identity whose address matches a raw `From` header, or nil when none does.
    ///
    /// Compared case-insensitively on the addr-spec alone: RFC 5321 makes the local part
    /// case-sensitive, but Gmail's own addresses are not, and a draft's stored header may carry a
    /// display name the `sendAs` listing does not.
    static func identity(matching header: String, in identities: [SendAsIdentity]) -> SendAsIdentity? {
        guard let email = AddressParser.parse(header).first?.email else { return nil }
        let wanted = email.lowercased()
        return identities.first { $0.email.lowercased() == wanted }
    }

    /// The thread Send and Archive would act on. `replyThreadId` is the authoritative one (it comes
    /// from the reply context fetched at compose-open); `parentThreadId` is the offline fallback,
    /// which is the same precedence `send()` uses to thread the message itself.
    ///
    /// A reopened draft is a reply exactly when it carries an In-Reply-To (read with its threading
    /// headers in `prefill`); a forward or a new message has none. It was `nil` for every reopened
    /// draft, so a reply saved and reopened lost the button (founder, 2026-11-02).
    private var archiveTarget: String? {
        switch intent {
        case .reply, .replyAll: return replyThreadId ?? parentThreadId
        case .editDraft:
            guard !(replyInReplyTo ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return parentThreadId
        default: return nil
        }
    }

    /// Whether this compose continues someone else's message. A FORWARD counts: it carries another
    /// person's words and continues a conversation, which is the situation a reply is in. Treating it
    /// as new would put a full introduction on top of a message the recipient is meant to read.
    nonisolated static func isReply(_ intent: Intent) -> Bool {
        switch intent {
        case .new: return false
        case .reply, .replyAll, .forward, .forwardAsAttachment: return true
        // A reopened draft could be either and the INTENT does not say which, so the intent alone
        // answers "new". `prefill` then decides for real from the draft's own In-Reply-To
        // (`isReplyDraft`, GRE-512 Task 6), once Gmail has been asked.
        case .editDraft: return false
        }
    }

    /// Whether a reopened draft counts as a reply for the signature setting and the quote rule: it
    /// carries an In-Reply-To (GRE-512 Task 6), or it is a forward. The one answer to that question,
    /// asked once, in `prefill`, of the headers read back from Gmail.
    ///
    /// A forward starts a new thread and so has no In-Reply-To, which made a reopened forward read as a
    /// NEW message while a live one reads as a reply (`isReply(.forward)`). Founder, 2026-09-28: a
    /// reopened forward "should just be" a regular forward. Its subject says so: "Fwd:" or "Fw:", the
    /// forms `Composer.forwardSubject` recognises.
    ///
    /// **A forward by its subject only when its body is forwarded too** (review 2026-09-28, C2): this
    /// app's quote was found (`quoteFound`), or Gmail web's forwarded-message block is there. A message
    /// written fresh with a subject that merely starts "FW:" has neither; counted as a forward, the
    /// quote rule turned its signature off under every setting. A Gmail-web forward keeps counting,
    /// and stays unsigned because its forwarded text cannot be placed (the signature would go under it).
    nonisolated static func isReplyDraft(_ headers: ThreadingHeaders, subject: String, plain: String,
                                         quoteFound: Bool) -> Bool {
        if !(headers.inReplyTo ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        let s = subject.trimmingCharacters(in: .whitespaces).lowercased()
        guard s.hasPrefix("fwd:") || s.hasPrefix("fw:") else { return false }
        return quoteFound || plain.contains(gmailForwardedMarker)
    }

    /// The line Gmail web opens a forwarded message with, in the plain part.
    nonisolated static let gmailForwardedMarker = "---------- Forwarded message ---------"

    /// True for a compose that started blank, so the window knows to focus To rather than the body.
    /// Deliberately a Bool and not the intent: the view has no other business knowing which kind of
    /// compose this is, and exposing the whole enum would invite it to grow opinions about the rest.
    public var startsBlank: Bool { if case .new = intent { return true }; return false }

    /// The prefilled state, captured ONCE at the end of `prefill`, so "has the user written
    /// anything" can be answered by comparison rather than by emptiness.
    ///
    /// Emptiness was the wrong question and is what created drafts nobody wrote: `prefill` seeds a
    /// reply with a recipient, a `Re:` subject and the quoted original, so the compose is never empty
    /// and the 2s autosave always fired (GRE-469).
    private struct Snapshot: Equatable {
        var to = "", cc = "", bcc = "", subject = "", body = ""
        /// Attachment IDENTITY, not bytes. A file attached to an otherwise-untouched reply, forward or
        /// reopened draft is work, and leaving it out of the comparison silently dropped it on Escape:
        /// `isDirty` said false, so nothing prompted and nothing saved. Ids are enough because
        /// `ComposeAttachment` is immutable once added, and they keep this comparison off `Data`.
        var attachmentIDs: [UUID] = []
        /// The address this will be sent from. Choosing an alias IS an edit, and leaving it out meant
        /// `isDirty` stayed false, `saveDraftNow` bailed, and a reopened draft sent from whatever
        /// address it already carried — the picker silently did nothing on the one intent that reads
        /// the draft back off the server (review I1, 2026-09-23).
        var fromEmail: String?
        /// A signature `prefill` cut out of a reopened draft, now switched OFF (final review, N1).
        /// Gmail's copy still holds that signature, so Signature off is a change it does not reflect,
        /// exactly like a typed one: it must be written. Always false for every other compose, where
        /// the signature is session state and never in Gmail's copy (GRE-468's reason for keeping
        /// `includeSignature` out of this comparison).
        var cutSignatureOff = false
        /// Each photo inside the text and its size (GRE-546): a resize changes no character, and a
        /// photo swapped for another of the same place would not either.
        var photos: [String] = []
        /// What the formatting would send (GRE-548/551, chain review): bold, a colour or a Quote changes
        /// no character, so a draft changed only that way was not dirty, not autosaved and not saved
        /// on close, and the change was lost. Only what `RichTextHTML` writes, never display state.
        var formatting: [String] = []
    }
    private var prefilled = Snapshot()
    /// The body as prefilled, kept whole when it holds photos (GRE-546): `prefilled.body` is only its
    /// string, which cannot restore a photo on Don't Save.
    private var prefilledBody = NSAttributedString()

    /// What every write sends: the files below the message, then each photo inside the text, inline
    /// (GRE-546). Built from the text at each write, so the text stays the one owner of its photos.
    /// Said while the message is over Gmail's limit as sent (GRE-293): the files (attachments, a
    /// forward's re-attached files, photos in the text) encoded, plus the body and headers. Nil within it.
    public var attachmentSizeNotice: String? {
        // The cheap question first (fix round 1): plain typing with no file attached and no photo in
        // the text never reaches the estimate, nor the scans of the body below. A message of text
        // alone is never near 25 MB.
        guard !attachments.isEmpty || body.containsAttachments else { return nil }
        let files = outgoingAttachments
        guard !files.isEmpty else { return nil }
        // The body without serialising it on every render: the plain alternative is the text, and the
        // HTML one is the text plus markup, taken as twice the text (an estimate, erring high for
        // ordinary prose). The signature goes into both alternatives.
        let typed = body.string.utf8.count
        let signature = includeSignature ? (signatureHTML?.utf8.count ?? 0) : 0
        let headers = [to, cc, bcc, subject, outgoingFrom ?? ""].reduce(0) { $0 + $1.utf8.count }
        let sizes = files.map { (size: $0.data.count, filename: $0.filename) }
        let estimate = AttachmentSizeGuard.estimatedMessageBytes(files: sizes, bodyBytes: 3 * typed + 2 * signature,
                                                                 headerBytes: headers)
        return AttachmentSizeGuard.notice(files: sizes, estimatedBytes: estimate)
    }

    /// Whether Send can go now (GRE-293): the ONE predicate behind the Send button, Send & Archive,
    /// Message > Send (⌘Return) and ⇧⌘D. Not while a send is in flight, not while the draft is moving to
    /// another account (fix round 1, C2), and not while the message is over Gmail's limit. A `.failed`
    /// send can be retried, so it is not in here.
    public var canSend: Bool { !isMovingAccount && sendState != .sending && attachmentSizeNotice == nil }

    private var outgoingAttachments: [ComposeAttachment] {
        attachments + RichTextHTML.inlineImages(in: body).map(\.asAttachment)
    }
    private static func photoState(_ body: NSAttributedString) -> [String] {
        RichTextHTML.inlineImages(in: body).map { "\($0.contentID) \($0.size.rawValue)" }
    }

    /// Each run's formatting as the HTML writer reads it, adjacent equal runs merged.
    static func formattingState(_ body: NSAttributedString) -> [String] {
        var out: [String] = [], last: String?, start = 0
        body.enumerateAttributes(in: NSRange(location: 0, length: body.length), options: []) { attrs, run, _ in
            let font = attrs[.font] as? NSFont
            let traits = font?.fontDescriptor.symbolicTraits ?? []
            let link = (attrs[.link] as? URL)?.absoluteString ?? (attrs[.link] as? String) ?? ""
            let parts: [String] = [
                CodeStyle.isCode(font) ? "code" : "", TextSize.of(font).rawValue,
                attrs[.fwFontFamily] as? String ?? "", attrs[.fwTextColor] as? String ?? "",
                attrs[.fwHighlight] as? String ?? "", traits.contains(.bold) ? "b" : "", traits.contains(.italic) ? "i" : "",
                (attrs[.underlineStyle] as? Int ?? 0) != 0 ? "u" : "", (attrs[.strikethroughStyle] as? Int ?? 0) != 0 ? "s" : "",
                link, attrs[.fwListKind] as? String ?? "", (attrs[.fwBlockQuote] as? Bool) == true ? "q" : "",
                (attrs[.fwIndent] as? Int).map(String.init) ?? "",
                TextAlignment.of(attrs[.paragraphStyle] as? NSParagraphStyle).rawValue,
            ]
            let key = parts.joined(separator: "|")
            if key != last {
                if let last { out.append("\(start) \(last)") }
                last = key; start = run.location
            }
        }
        if let last { out.append("\(start) \(last)") }
        return out
    }

    /// What the last SUCCESSFUL save wrote, or nil if nothing has been written yet.
    ///
    /// Separate from `prefilled` on purpose, and this is the whole point of GRE-474 item 2. Pressing
    /// Save wrote the draft twice: `saveDraftNow()`, then `dismiss()` fired `onDisappear`, which ran
    /// `finalizeOnClose`, which called `saveDraftNow()` again with identical content, because `isDirty`
    /// compares against `prefilled` and `prefilled` never moves.
    ///
    /// The obvious fix is to refresh `prefilled` after a save. DO NOT: `discardChanges` writes
    /// `prefilled` back, so after a 2s autosave Discard would restore the autosaved EDIT instead of the
    /// pre-session content. That is the nominal-revert defect the design's 4.1 exists to prevent, and
    /// `testDiscardStillRevertsToPreSessionContentAfterASave` fails the moment the two are conflated.
    private var lastSaved: Snapshot?

    /// The attachments as prefilled, kept WHOLE (a forward re-attaches the original's files, GRE-292)
    /// so `discardChanges` can put them back. `Snapshot` carries only their ids, because it is compared
    /// on every keystroke.
    private var prefilledAttachments: [ComposeAttachment] = []

    /// Compares `body.string`, NOT the attributed value: formatting-only changes do not count as
    /// content. Comparing attributed strings would be expensive on every keystroke and would call a
    /// cursor move dirty (spec §10).
    public var isDirty: Bool { liveSnapshot() != prefilled }

    private func liveSnapshot() -> Snapshot {
        Snapshot(to: to, cc: cc, bcc: bcc, subject: subject, body: body.string,
                 attachmentIDs: attachments.map(\.id), fromEmail: selectedIdentity?.email,
                 cutSignatureOff: cutSignatureHTML != nil && !includeSignature, photos: Self.photoState(body),
                 formatting: Self.formattingState(body))
    }

    /// True once `send()` has handed this compose to the durable outbox. From there the draft belongs
    /// to the outbox, which will `drafts.send` it, so nothing may write it back or delete it:
    /// `finalizeOnClose`, `discardChanges` and the Escape dialog all stop here. `.failed` is
    /// deliberately NOT included, because the send never happened and the content is still the
    /// user's to save or discard.
    public var isSendCommitted: Bool {
        sendState == .sending || sendState == .queued || sendState == .sent
    }

    /// `send()` calls still running. Counted from their first line: `send()` can wait on an autosave, or
    /// for the From addresses, before it says `.sending`.
    @ObservationIgnored private var sendsRunning = 0

    /// Send was pressed and its outcome is not known yet: not in the outbox, not refused. Quitting waits
    /// for it (`OpenComposeWindows`).
    var isSendUnsettled: Bool { sendsRunning > 0 && !isSendCommittedAndSettled }
    /// The outbox has the message: it is on disk, and goes at the next launch if not before.
    var isSendCommittedAndSettled: Bool { sendState == .queued || sendState == .sent }

    /// Returns once no send is unsettled. Polled, so every way out of `send()` counts without each having
    /// to say so; a send ends by itself, at the latest when its network calls time out.
    func waitForSendToSettle() async {
        while isSendUnsettled { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Whether this window holds something Gmail does not: what `saveDraftNow` would write. Not `isDirty`,
    /// which compares with the text the window opened on and so stays true after every save.
    var hasUnsavedWork: Bool {
        !isSendCommitted && !isReadOnlyDraft && !handedOff && differsFromLastWrite(liveSnapshot())
    }

    /// True once this compose session has created a draft on the server. Distinguishes a draft we
    /// made from one that existed before the window opened, which must never be deleted.
    public var didCreateDraftThisSession: Bool { draftId != nil && !isEditingExistingDraft }

    /// Every From address the SENDING account can send as, primary first (GRE-199). Empty until
    /// `prefill` finishes, and empty for good on an account whose `sendAs` list could not be read.
    public private(set) var identities: [SendAsIdentity] = []
    /// Which of them this message goes out as.
    ///
    /// A method rather than a settable property, deliberately: choosing an address also moves the
    /// signature, because in Gmail a signature belongs to the address and not to the message. A
    /// `didSet` would do the same thing invisibly, and `@Observable` does not carry property
    /// observers through cleanly anyway.
    public private(set) var selectedIdentity: SendAsIdentity?
    /// The sending account's From addresses could not be read (review 3-compose-send #3): offline at
    /// open, a 429, a token hiccup. Then nothing here knows which address this message goes from, so
    /// Send waits until a retry reads them (`reloadIdentitiesIfUnavailable`) and the window says why
    /// (`fromUnavailableNotice`). A reopened draft keeps its own From header meanwhile
    /// (`draftFromHeader`), so an autosave cannot rewrite an alias draft as the primary's.
    public private(set) var identitiesUnavailable = false
    public var fromUnavailableNotice: String? { identitiesUnavailable ? Self.fromUnavailableMessage : nil }
    static let fromUnavailableMessage = "Couldn't read your From addresses from Gmail, so this message "
        + "can't be sent until they load. Check your connection."
    /// A reopened draft's own From header, as Gmail holds it: written back verbatim while
    /// `identitiesUnavailable`, never replaced by nothing.
    private var draftFromHeader: String?
    /// What a reply's original was addressed to, kept so a late read of the From addresses picks the
    /// alias it came to, as an ordinary open would.
    private var replyAddressed: [String]?
    private var identityRetryTask: Task<Void, Never>?

    /// Every account the From picker may offer, grouped, each labelled with the account title the
    /// sidebar's own scope picker uses (`Account.title`; multi-account compose spec 2.4).
    ///
    /// A reply, reply-all, forward, forward-as-attachment or reopened draft collapses to ONE group,
    /// the sending account's own `identities`: sending it from another mailbox would break threading
    /// and put the sent copy in the wrong Sent, so there is nothing else to offer. A new message lists
    /// every account, the sending account first (so the picker's current choice is always the top
    /// row) and the rest in sidebar order. Built once in `init`, alongside `identities`, which it
    /// reuses for the sending account's own group rather than asking `sendAs` twice.
    public private(set) var identityGroups: [(accountId: String, accountTitle: String, identities: [SendAsIdentity])] = []

    /// Every account's identities the From picker may offer, for `identityGroups`. Kept apart from
    /// `init` for readability: it depends only on `sendingAccountId`, the already-loaded `identities`
    /// and the injected `store`/`sendAs`, all of which are set by the time it runs.
    private func loadIdentityGroups(store: MailStore) async -> [(accountId: String, accountTitle: String, identities: [SendAsIdentity])] {
        let sendingTitle = (try? await store.account(id: sendingAccountId))?.title ?? sendingAccountId
        let ownGroup = (accountId: sendingAccountId, accountTitle: sendingTitle, identities: identities)
        guard case .new = intent else { return [ownGroup] }
        let others = ((try? await store.accounts()) ?? []).filter { $0.id != sendingAccountId }
        // Asked all at once (GRE-518 item 5): one after another, each account added a full round trip
        // before the window was ready. The answers come back in any order and are put back in the
        // sidebar's, which is what the picker lists them in.
        let sendAs = sendAs
        let addresses = await withTaskGroup(of: (String, [SendAsIdentity]).self) { group in
            for account in others {
                group.addTask { (account.id, (try? await sendAs.addresses(accountId: account.id)) ?? []) }
            }
            var byAccount: [String: [SendAsIdentity]] = [:]
            for await (id, list) in group { byAccount[id] = list }
            return byAccount
        }
        return [ownGroup] + others.map {
            (accountId: $0.id, accountTitle: $0.title, identities: addresses[$0.id] ?? [])
        }
    }

    /// Whether a From-picker account switch is currently moving a draft (GRE-512 fix round 1, C2).
    ///
    /// Set for the WHOLE move (`moveToAccount`'s entire body, not just the create round trip), so
    /// nothing can interleave with it: `send()`, `discardChanges()` and `selectIdentity()` all refuse
    /// while this is true, and `ComposeWindow` disables Send, Discard and the From picker to match.
    /// Without this a concurrent send during the move's create could enqueue under the OLD account
    /// while the move went on to adopt a draft under the NEW one -- a live duplicate of a message
    /// already on its way -- or a second pick could start a SECOND create before the first one's
    /// delete had even run.
    public private(set) var isMovingAccount = false

    /// Choose an address to send from.
    ///
    /// Choosing one in the SENDING account only moves the signature, same as always: in Gmail a
    /// signature belongs to the address, not the message. Choosing one in a DIFFERENT account moves
    /// the whole message there (multi-account compose spec 2.4-2.5) and is reachable only for a brand
    /// new compose: a reply, reply-all, forward, forward-as-attachment or reopened draft's
    /// `identityGroups` holds only its own account to begin with, so their pickers cannot construct
    /// this call; guarded here too so nothing else can reach it by calling this directly.
    ///
    /// Refuses outright (fix round 1) when a move is already in progress (`isMovingAccount`, a second
    /// pick must wait its turn, C2) or when `identity` is not actually a member of `accountId`'s own
    /// group (a wrong-From guard, promoted item 6): a stale identity object, or one from another
    /// account entirely, must never be accepted just because it was handed to this method.
    public func selectIdentity(_ identity: SendAsIdentity, accountId: String) async {
        // `!isSendCommitted` (final review, I1), like `send()` and `discardChanges()`: once the message
        // is handed to the outbox, a new From (or a whole account move) would describe a message that
        // is no longer this window's to change. The view disables the picker too; the model refuses on
        // its own.
        guard !isMovingAccount, !isSendCommitted else { return }
        guard identityGroups.first(where: { $0.accountId == accountId })?.identities.contains(identity) == true
        else { return }
        guard accountId != sendingAccountId else {
            guard identity != selectedIdentity else { return }
            // A From change landed, so an earlier failed move's notice, which names the address the
            // message still sent from, is out of date (review 2026-09-28, C5).
            moveNotice = nil
            applySignatureRule(from: selectedIdentity, to: identity)
            selectedIdentity = identity
            signatureHTML = SignatureChoice.usable(identity.signatureHTML)
            scheduleAutosave()
            return
        }
        guard case .new = intent else { return }
        await moveToAccount(accountId, identity: identity)
    }

    /// Moves a brand-new message's sending account, and, if one exists, its saved draft (spec 2.5).
    ///
    /// **Create in the new account before deleting from the old one, never the other way round.**
    /// Gmail has no "move a draft between accounts", so this is always a create-plus-delete, and the
    /// ORDER decides what a failed create leaves behind. Create-then-delete: if the create throws,
    /// the old draft and the old sending account are untouched -- exactly the state before the user
    /// touched the picker -- and the failure is surfaced. Delete-then-create would risk the one outcome
    /// this whole method exists to prevent: a delete that succeeds followed by a create that fails
    /// loses the draft's content outright, with nothing left in either account.
    private func moveToAccount(_ accountId: String, identity: SendAsIdentity) async {
        isMovingAccount = true
        // A single exit point for the flag, everything waiting on `waitForNoMove` (fix round 2, item
        // 2), and whether a completed move leaves a followup autosave to schedule (fix round 2, item
        // 4). `scheduleFollowupAutosave` is set at the two SUCCESS points below and read only here,
        // once `isMovingAccount` has already been set back to false on the line above it -- scheduling
        // it from inside `finishMoving` itself, while still mid-move, was the bug: the trailing
        // old-draft delete could outlast a short autosave delay, and `saveDraftNow`'s own
        // `isMovingAccount` guard would then refuse the very autosave this move just armed, with
        // nothing left to re-schedule it.
        var scheduleFollowupAutosave = false
        defer {
            isMovingAccount = false
            let waiters = moveWaiters
            moveWaiters = []
            for waiter in waiters { waiter.resume() }
            if scheduleFollowupAutosave { scheduleAutosave() }
        }
        // C1: never start moving while a save (an autosave, most often) is still writing. Reading
        // `draftId` as nil ("nothing to move yet") while that write is in flight is exactly how a
        // switch and a save used to race: the switch would flip the account on the strength of a nil
        // that was about to stop being true, and the save would then return and adopt a draft id under
        // the account it had just left.
        await waitForNoSaveInFlight()
        guard let oldDraftId = draftId else {
            // Nothing saved yet: there is no draft to move, only the account and the address.
            finishMoving(to: accountId, identity: identity)
            scheduleFollowupAutosave = true
            return
        }
        // A move deletes the old draft (GRE-198): never one Gmail holds a newer version of.
        if await gmailChangedDraft(oldDraftId, accountId: sendingAccountId) {
            moveNotice = Self.draftConflictMoveMessage
            return
        }
        let oldAccountId = sendingAccountId
        let html = RichTextHTML.html(from: body)
        let text = RichTextHTML.plainText(from: body)
        let newFrom = Self.formatted(identity.email, in: [identity])
        // I1: what is ACTUALLY being written, captured NOW, before the round trip -- not after, when
        // keystrokes typed during the await would be wrongly marked already-saved and silently
        // dropped by the very next autosave's "nothing changed since `lastSaved`" guard.
        let written = Snapshot(to: to, cc: cc, bcc: bcc, subject: subject, body: body.string,
                               attachmentIDs: attachments.map(\.id), fromEmail: identity.email,
                               photos: Self.photoState(body), formatting: Self.formattingState(body))
        do {
            let created = try await composing.saveDraft(to: draftRecipients(), cc: parse(cc), bcc: parse(bcc),
                                                        subject: subject, text: text, html: html,
                                                        attachments: outgoingAttachments, threadId: parentThreadId,
                                                        from: newFrom, inReplyTo: threadingHeaders.inReplyTo,
                                                        references: threadingHeaders.references, accountId: accountId)
            // C2: re-check the move is still wanted before adopting anything. `isMovingAccount` already
            // refuses a concurrent send, discard or second pick for as long as this function runs, so
            // none of these SHOULD be able to disagree by the time the create above returns; kept
            // anyway, because this is the one place that pays for being wrong -- adopting a draft
            // nobody wants any more, or one that no longer matches what `draftId` says right now.
            guard !isSendCommitted, draftId == oldDraftId else {
                await deleteDraftOrRemember(id: created.draftId, accountId: accountId)
                return
            }
            draftId = created.draftId
            writtenMessageID = created.messageId
            rewriteAfterConflict = false
            draftWrites += 1
            finishMoving(to: accountId, identity: identity)
            lastSaved = written
            // The content is already safe in the new account, so a failure here loses nothing, but it
            // does leave a full copy of this message in the OLD account's Drafts, and once this one is
            // sent that copy is a second, unsent-looking version of it (final review, C4). So a failed
            // delete is remembered and retried rather than dropped.
            await deleteDraftOrRemember(id: oldDraftId, accountId: oldAccountId)
            scheduleFollowupAutosave = true
        } catch {
            // The create failed: keep the old draft, keep the old sending account, say so. Never
            // switch `sendingAccountId` or touch `draftId` on this path -- the message must go on
            // pointing at the draft that still exists. On `moveNotice`, not `fail` (GRE-518 item 4).
            let stays = selectedIdentity?.email ?? "the current account"
            moveNotice = "Couldn't move this message to \(identity.email), so it still sends from \(stays). "
                + "\(error.localizedDescription)"
        }
    }

    /// The part of an account switch that always happens: move `sendingAccountId`, the chosen
    /// identity and signature, and this account's own `identities`/`identityGroups` ordering (so the
    /// picker's own account sorts first again). Shared by the with-a-draft and without-a-draft paths.
    ///
    /// Does NOT schedule the followup autosave itself (fix round 2, item 4): see `moveToAccount`'s
    /// `scheduleFollowupAutosave`, which does that once `isMovingAccount` has already cleared.
    private func finishMoving(to accountId: String, identity: SendAsIdentity) {
        moveNotice = nil   // a move that lands answers any earlier one that did not
        // An address picked from another account is a known From (review 3-compose-send #3).
        identitiesUnavailable = false
        identityRetryTask?.cancel()
        applySignatureRule(from: selectedIdentity, to: identity)
        sendingAccountId = accountId
        selectedIdentity = identity
        signatureHTML = SignatureChoice.usable(identity.signatureHTML)
        identities = identityGroups.first(where: { $0.accountId == accountId })?.identities ?? [identity]
        makeAccountLead(accountId)
        // The people this account writes to, not the one it left.
        addressBook = []
        contacts = []
        suggestionIndex = .empty
        Task { await loadAddressBook() }
    }

    /// The suggestions for a recipient field holding `field`, remembered until the text or the book
    /// changes. Reads `suggestionIndex` on every call, cached or not, so the view that asks still redraws
    /// when the book lands.
    public func suggestions(for field: String) -> [RecipientSuggestion] {
        let index = suggestionIndex
        if let hit = suggestionCache[field] { return hit }
        let found = RecipientSuggestions.suggestions(for: field, index: index)
        if suggestionCache.count >= 64 { suggestionCache = [:] }
        suggestionCache[field] = found
        return found
    }

    /// Reads the sending account's address book. Your own addresses (the account's and every alias it
    /// sends as) are left out: you never suggest yourself.
    public func loadAddressBook() async {
        addressBookGeneration += 1
        let mine = addressBookGeneration
        let accountId = sendingAccountId
        var own = Set(identities.map { $0.email.lowercased() })
        if let email = (try? await store.account(id: accountId))?.email { own.insert(email.lowercased()) }
        let book = (try? await store.addressBook(accountId: accountId, excluding: own)) ?? []
        guard mine == addressBookGeneration, accountId == sendingAccountId else { return }
        // The book is usable as soon as it lands; contacts merge in when they do.
        addressBook = book
        if contacts.isEmpty { suggestionIndex = RecipientSuggestions.index(book: book) }
        // The sending account's contacts plus the Mac's, never another account's (GRE-381). Yourself is
        // left out of these as of the book.
        let found = await contactsForAccount(accountId).filter { !own.contains($0.address.lowercased()) }
        guard mine == addressBookGeneration, accountId == sendingAccountId else { return }
        // The merge of a big directory is not done on the main actor.
        let merged = await Task.detached(priority: .userInitiated) {
            RecipientSuggestions.index(book: book, contacts: found)
        }.value
        guard mine == addressBookGeneration, accountId == sendingAccountId else { return }
        contacts = found
        suggestionIndex = merged
    }

    /// Re-sorts `identityGroups` so `accountId`'s group is first, matching what a fresh `init` would
    /// have built for whichever account is sending now. A no-op when it already leads or is unknown
    /// (single-account `identityGroups` never contains anything else to move).
    private func makeAccountLead(_ accountId: String) {
        guard let index = identityGroups.firstIndex(where: { $0.accountId == accountId }), index != 0 else { return }
        let moved = identityGroups.remove(at: index)
        identityGroups.insert(moved, at: 0)
    }

    /// Whether to offer the picker at all. One address is not a choice, and another Mac mail app hides the row
    /// in that case too.
    public var canChooseIdentity: Bool { identities.count > 1 || identityGroups.count > 1 }

    /// Gmail's signature for the address this will be sent from (GRE-199), or nil when the account has
    /// none set as its default. Carried as HTML and never passed through the editor: see
    /// `ComposeAssembly` for why.
    public private(set) var signatureHTML: String?
    /// Whether to sign THIS message. The reason the signature is a
    /// control rather than something silently appended.
    public var includeSignature = true
    /// True when there is a signature to offer at all, so the control can be hidden rather than shown
    /// empty on an account that has none.
    public var hasSignature: Bool { signatureHTML != nil }

    private let intent: Intent
    /// The account this message is drafted in and sends from (GRE-512). Taken from the intent: a
    /// reply, reply-all, forward or forward-as-attachment sends from the account that RECEIVED the
    /// message, a reopened draft from the account it was written in, and a new message from the
    /// account the intent names. Every draft, send and From-address call below passes it; nothing in
    /// this type may reach a Gmail account any other way.
    public private(set) var sendingAccountId: String
    /// For the address book behind recipient autocomplete, read per sending account.
    private let store: MailStore
    /// The SENDING account's correspondents, for recipient autocomplete (founder, 2026-09-29). Empty
    /// until `loadAddressBook` lands, which the window starts once it is on screen, so opening compose
    /// never waits on it; a From move to another account reads that account's instead.
    public private(set) var addressBook: [AddressBookEntry] = [] {
        didSet { suggestionCache = [:] }
    }
    /// The sending account's contacts and the Mac's, merged (GRE-381), read beside `addressBook` and
    /// replaced with it. Setting either clears the memo below.
    public private(set) var contacts: [ResolvedContact] = [] {
        didSet { suggestionCache = [:] }
    }
    /// The book and contacts merged and indexed, what `suggestions(for:)` queries. Replaced when either lands.
    private var suggestionIndex = RecipientSuggestions.Index.empty {
        didSet { suggestionCache = [:] }
    }
    /// Reads those for one account. Injected: the app target hands in `ContactPhotos`, tests a fake.
    private let contactsForAccount: @Sendable (String) async -> [ResolvedContact]
    /// `suggestions(for:)`'s answers by field text (review, 2026-09-30). The compose window's body is
    /// re-evaluated on every keystroke in the MESSAGE, and each evaluation asked To, Cc and Bcc to
    /// filter the whole book again. Not observed: it is a memo, not state anything should redraw for.
    @ObservationIgnored private var suggestionCache: [String: [RecipientSuggestion]] = [:]
    /// Bumped by every load, so a read for the account a From move just left cannot land late.
    private var addressBookGeneration = 0
    private let composing: any MailComposing
    private let outbox: any Outboxing
    private let bodyFetch: any BodyFetching
    private let attachmentFetch: any AttachmentFetching
    private let sendAs: any SendAsListing
    /// Only for forward-as-attachment, which needs the original's exact bytes.
    private let rawSource: any RawSourceFetching
    /// The Undo Send window, in seconds. Zero sends immediately, which is what every caller that has
    /// no opinion gets: a delay nobody asked for is a delay nobody can explain.
    private let undoSendDelay: Double
    /// When a signature goes on without being asked for (GRE-508). Injected as a VALUE rather than
    /// read from `@AppStorage` here, so the rule is testable without a defaults domain.
    private let signatureUse: SignatureUse
    /// Each address's own choice, lowercased (founder, 2026-12-01: Settings > Signatures). An address
    /// missing here falls back to `signatureUse`.
    private let signatureUseByAddress: [String: SignatureUse]
    /// A new From whose rule differs applies it (founder, 2026-12-01, per address); the same rule leaves
    /// the user's own on or off alone. Not for a reopened draft, whose choice came from the draft.
    private func applySignatureRule(from old: SendAsIdentity?, to new: SendAsIdentity) {
        if case .editDraft = intent { return }
        let rule = signatureRule(for: new.email)
        guard rule != signatureRule(for: old?.email) else { return }
        includeSignature = rule.includesSignature(isReply: Self.isReply(intent))
    }
    /// The rule for the address this message sends from.
    private func signatureRule(for email: String?) -> SignatureUse {
        email.flatMap { signatureUseByAddress[$0.lowercased()] } ?? signatureUse
    }
    /// The text selected in the replied-to message when Reply was pressed (founder, 2026-09-29): quoted
    /// in place of the whole message. Nil quotes the whole message, as always.
    private let quotedSelection: String?
    /// The photos the reading pane drew in the replied-to or forwarded message when Reply or Forward was
    /// pressed (GRE-553): the quote carries none it did not draw. Nil when the pane could not say (the
    /// message was not on screen). The HTML rules apply either way (`RichTextImport`).
    private let drawnPhotos: Set<String>?

    public init(intent: Intent, store: MailStore, composing: any MailComposing,
                bodyFetch: any BodyFetching = NoBodyFetch(), outbox: any Outboxing = NoOutbox(),
                attachmentFetch: any AttachmentFetching = NoAttachmentFetch(),
                sendAs: any SendAsListing = NoSendAs(), undoSendDelay: Double = 0,
                rawSource: any RawSourceFetching = NoRawSource(),
                signatureUse: SignatureUse = .always,
                signatureUseByAddress: [String: SignatureUse] = [:],
                quotedSelection: String? = nil, drawnPhotos: Set<String>? = nil,
                contactsForAccount: @escaping @Sendable (String) async -> [ResolvedContact] = { _ in [] }) async {
        self.contactsForAccount = contactsForAccount
        self.quotedSelection = quotedSelection
        self.drawnPhotos = drawnPhotos
        self.rawSource = rawSource
        self.signatureUse = signatureUse
        self.signatureUseByAddress = Dictionary(signatureUseByAddress.map { ($0.key.lowercased(), $0.value) },
                                                uniquingKeysWith: { first, _ in first })
        self.undoSendDelay = undoSendDelay
        self.intent = intent; self.composing = composing
        self.store = store
        self.sendingAccountId = Self.account(of: intent)
        self.bodyFetch = bodyFetch; self.outbox = outbox; self.attachmentFetch = attachmentFetch
        self.sendAs = sendAs
        // Before `prefill`, so the snapshot `prefilled` takes below already holds it and a compose the
        // user never touched is not reported dirty by the mere presence of a signature (GRE-468).
        // Set before `prefill` for readability rather than for correctness, and the distinction is
        // worth stating because the first draft of this comment claimed otherwise and a mutation test
        // caught it: moving this below the `prefilled` snapshot changes NOTHING. `includeSignature`
        // itself is not part of `Snapshot`, because it is not part of the draft either:
        // `ComposeAssembly` adds the signature at SEND time and it never enters the body, so a saved
        // draft cannot record the choice in the first place. It is session state, and correctly not
        // dirt. The one exception is a reopened draft whose signature `prefill` cut out (Undo Send's
        // leftover): Gmail's copy DOES hold that signature, so switching it off is recorded, as
        // `Snapshot.cutSignatureOff` (final review, N1).
        includeSignature = signatureUse.includesSignature(isReply: Self.isReply(intent))
        let started = ContinuousClock.now
        do {
            identities = try await sendAs.addresses(accountId: sendingAccountId)
        } catch {
            identities = []
            identitiesUnavailable = true
        }
        let sendAsDone = ContinuousClock.now
        // Assigned rather than routed through `selectIdentity`, so prefill does not schedule an
        // autosave on a compose the user has not touched — GRE-469's defect exactly.
        selectedIdentity = SignatureChoice.identity(in: identities)
        signatureHTML = SignatureChoice.signature(in: identities)
        // Now that the From address is known, its own rule (a reopened draft decides again below).
        includeSignature = signatureRule(for: selectedIdentity?.email).includesSignature(isReply: Self.isReply(intent))
        identityGroups = await loadIdentityGroups(store: store)
        let groupsDone = ContinuousClock.now
        await prefill(store: store)
        prefilledAttachments = attachments
        prefilled = liveSnapshot()
        prefilledBody = body
        if identitiesUnavailable { scheduleIdentityRetry() }
        // Compose open timing (founder, 2026-09-30: "opening compose takes a solid 1 second").
        PerfTrace.log.notice("""
            compose open \(Self.kind(intent), privacy: .public): send-as \(PerfTrace.ms(started, sendAsDone)) ms, \
            other accounts \(PerfTrace.ms(sendAsDone, groupsDone)) ms (\(max(0, self.identityGroups.count - 1)) accounts), \
            prefill \(PerfTrace.ms(groupsDone)) ms, model \(PerfTrace.ms(started)) ms
            """)
    }

    /// The intent's kind for a timing line, never its ids.
    private nonisolated static func kind(_ intent: Intent) -> String {
        switch intent {
        case .new: "new"
        case .reply: "reply"
        case .replyAll: "replyAll"
        case .forward: "forward"
        case .forwardAsAttachment: "forwardAsAttachment"
        case .editDraft: "editDraft"
        }
    }

    /// The account an intent sends from. Every case carries one, so this is a read, never a guess.
    nonisolated static func account(of intent: Intent) -> String {
        switch intent {
        case .new(_, let accountId, _), .reply(_, let accountId), .replyAll(_, let accountId),
             .forward(_, let accountId), .forwardAsAttachment(_, let accountId), .editDraft(_, let accountId):
            return accountId
        }
    }

    /// Every case that names an existing message now carries its account (see the enum above), so
    /// every read in here is a scoped `store...(id:accountId:)` call from the start: no bare id, no
    /// scan, no guess. `m.accountId` below always equals the `accountId` the intent carried, since `m`
    /// was fetched scoped to it; it is used rather than re-naming the intent's own value only because
    /// it reads better alongside `m.threadId`, `m.sender` etc. two lines below.
    private func prefill(store: MailStore) async {
        switch intent {
        case .new(let recipient, _, let seed):
            // Before the snapshot `init` takes after this, so a message a link filled in is the
            // starting point, not an edit: closing it untouched asks nothing and autosaves nothing.
            to = recipient
            cc = seed.cc
            bcc = seed.bcc
            subject = seed.subject
            if !seed.body.isEmpty { body = NSAttributedString(string: seed.body) }
        case .forwardAsAttachment(let id, let accountId):
            guard let m = try? await store.message(id: id, accountId: accountId) else { return }
            // `Fwd:` like any other forward, and a new thread like any other forward. What differs is
            // the BODY, which stays empty: the whole point is that the original is the attachment, so
            // quoting it as well would send it twice.
            subject = Self.forwardSubject(m.subject ?? "")
            await attachOriginal(messageID: id, accountId: m.accountId, subject: m.subject ?? "")
        case .reply(let id, let accountId), .replyAll(let id, let accountId), .forward(let id, let accountId):
            guard let m = try? await store.message(id: id, accountId: accountId) else { return }
            subject = m.subject ?? ""
            // reply/replyAll thread (and its account); forward = new thread, no account to carry either.
            if case .forward = intent {} else { parentThreadId = m.threadId; replyTargetAccountId = m.accountId }
            // A reply goes from the alias the message came to (founder, 2026-11-11, Gmail's default),
            // with that alias's signature, exactly as choosing it in the From menu would.
            if case .forward = intent {} else {
                let addressed = ([m.sender ?? ""] + [m.toRecipients ?? "", m.cc ?? ""])
                    .flatMap { AddressParser.parse($0).map(\.email) }
                replyAddressed = addressed
                if let alias = SignatureChoice.replyIdentity(in: identities, addresses: addressed),
                   alias != selectedIdentity {
                    selectedIdentity = alias
                    signatureHTML = SignatureChoice.usable(alias.signatureHTML)
                    // The alias's own rule, not the primary address's decided above (review 2026-12-01).
                    includeSignature = signatureRule(for: alias.email).includesSignature(isReply: Self.isReply(intent))
                }
            }
            // A reply quotes what was selected, when something was; a forward always carries the whole
            // message, since its point is to pass that message on.
            let selection: String? = { if case .forward = intent { return nil } else { return quotedSelection } }()
            var stored = try? await store.body(messageID: id, accountId: m.accountId)
            // A body never downloaded is fetched now, as `.editDraft` does (review 3-compose-send #1):
            // without it the quote is empty, and since the fetch is also what records the original's
            // attachments, a forward would carry none of them either. Still missing after the fetch
            // (offline, Gmail refused): said on screen, never a silently empty forward.
            if stored == nil {
                await bodyFetch.fetchBody(messageID: id, accountId: m.accountId)
                stored = try? await store.body(messageID: id, accountId: m.accountId)
                if stored == nil {
                    if case .forward = intent {
                        originalUnavailableNotice = Self.forwardOriginalUnavailableNotice
                    } else {
                        originalUnavailableNotice = Self.replyOriginalUnavailableNotice
                    }
                }
            }
            // Photos inside the original's text come along in the quote, in place (GRE-550), from the
            // files the reading pane already saved: the quote is then the original's DISPLAYED text
            // (`RichTextImport`, the same text as security review M1's rule), photos and all. A photo
            // that cannot be had leaves the quote as words only, as before: a reply never fails over
            // a quoted picture. A selection is quoted as selected, words only.
            if selection == nil, let html = stored?.html, html.range(of: "cid:", options: .caseInsensitive) != nil,
               let imported = await importPhotos(messageID: id, accountId: m.accountId, html: html, store: store,
                                                 quoting: true, drawn: drawnPhotos),
               !imported.photos.isEmpty {
                body = Self.quote(sender: m.sender ?? "", date: m.internalDate, text: imported.text)
                quotedPhotoBytes = imported.bytes
            } else {
                let quoted = selection ?? Self.quotableBody(stored)
                body = Self.quote(sender: m.sender ?? "", date: m.internalDate, plain: quoted)
            }
            let isAll: Bool = { if case .replyAll = intent { return true } else { return false } }()
            if case .forward = intent {} else {
                do {
                    // The SENDING account's own address (GRE-512), which reply-all must drop. Not the
                    // app-wide `selfAddress` (the first account's): replying-all from a second account
                    // would otherwise keep that account's own address on the recipients, mailing itself,
                    // and drop the first account's address, which is a real recipient here.
                    //
                    // `Account.email` is nil until a sync has resolved it, and falling back to "" there
                    // would exclude nobody -- reply-all would keep the sending account's own address on
                    // the recipients the very first time it is used. `identities` (loaded in `init`,
                    // scoped to this same `sendingAccountId`) has its own answer: the PRIMARY `sendAs`
                    // address, which is this account's own by definition. Still never the app-wide
                    // `selfAddress` -- that is the first account's, not necessarily this one's (Task 2
                    // review, controller ruling item 1).
                    let own = (try? await store.account(id: sendingAccountId))?.email
                        ?? identities.first(where: \.isPrimary)?.email ?? ""
                    // And every send-as address of that SAME account (GRE-518 item 6, Gmail's rule): an
                    // alias of yours is you too. `identities` is scoped to `sendingAccountId`, so no
                    // other account's address joins the set; that one is a real recipient here.
                    let mine = Set(([own] + identities.map(\.email)).filter { !$0.isEmpty })
                    let ctx = try await composing.replyContext(parentID: id, all: isAll, selfAddresses: mine,
                                                               accountId: sendingAccountId)
                    to = ctx.to; cc = ctx.cc; subject = ctx.subject
                    replyInReplyTo = ctx.inReplyTo; replyReferences = ctx.references; replyThreadId = ctx.threadId
                } catch {
                    // offline fallback: local sender + local thread. Mirror the foundation's
                    // `replySubject` locally (FarnsworthUI can't import GmailSync) so the reply still
                    // goes out `Re:`-prefixed even when the compose-open header fetch fails.
                    to = m.sender ?? ""; replyThreadId = m.threadId; subject = Self.replySubject(m.subject ?? "")
                }
            }
            // GRE-292: a forward carries the original's attachments; reply/reply-all do not. The bytes
            // aren't stored locally (the `attachment` table is metadata only), so fetch them via the seam.
            if case .forward = intent {
                await reattachOriginalAttachments(messageID: id, accountId: m.accountId, store: store)
            } else {
                // A reply can take them on request (GRE-547, Apple Mail's Include Attachments): offered
                // only when the original has files that can be downloaded (an inline part cannot).
                let files = (try? await store.attachments(forMessage: id, accountId: m.accountId)) ?? []
                if files.contains(where: { !$0.id.hasPrefix("inline-") }) { originalWithFiles = (id, m.accountId) }
            }
        case .editDraft(let messageID, let accountId):
            guard let m = try? await store.message(id: messageID, accountId: accountId) else { return }
            writtenMessageID = m.id
            subject = m.subject ?? ""
            to = m.toRecipients ?? ""; cc = m.cc ?? ""; bcc = m.bcc ?? ""
            // GRE-377/375: the draft body may not be cached locally (the app fetches bodies on demand,
            // and a freshly-synced draft has none) -> fetch it before prefilling, else the editor opens blank.
            //
            // `m.accountId`, the draft's own account, like the forward re-attach above and
            // `ReadingPaneModel`'s reads (Task 6 fix round 1). A second account's draft fetched with
            // the first account's credentials would 404 and stay blank.
            var stored = try? await store.body(messageID: m.id, accountId: m.accountId)
            if (stored?.plain ?? "").isEmpty {
                await bodyFetch.fetchBody(messageID: m.id, accountId: m.accountId)
                stored = try? await store.body(messageID: m.id, accountId: m.accountId)
            }
            // A draft with photos inside its text opens from its HTML, photos in place (GRE-546): its
            // plain part has none, so opening that and saving would delete them. Locked when a photo
            // cannot be had, for the same reason.
            var opened = NSAttributedString(string: stored?.plain ?? "")
            var openedPhotos: [InlinePhoto] = []
            var openedPhotoBytes = Set<Data>()
            if let html = stored?.html, html.range(of: "cid:", options: .caseInsensitive) != nil {
                if let imported = await importPhotos(messageID: m.id, accountId: m.accountId,
                                                          html: html, store: store) {
                    opened = imported.text
                    openedPhotos = imported.photos
                    openedPhotoBytes = imported.bytes
                } else {
                    readOnlyDraftNotice = Self.photosUnavailableNotice
                }
            } else if let html = stored?.html, !html.isEmpty {
                // Any other draft with an HTML part opens from that too, as its paragraphs (live check,
                // 2026-11-04): Gmail web hard-wraps a draft's plain part at about 76 characters, and opened
                // from it, those wraps became line breaks that the next save wrote into the HTML.
                opened = RichTextImport.attributed(html: html, photos: [:]).text
            }
            let plain = opened.string
            // The quoted original, found again and marked (GRE-512 Task 6 fix 1, I1), so a signature
            // added at send lands ABOVE it, exactly as on a live reply. Only the attribute changes:
            // `Snapshot` compares the string and `RichTextHTML` does not render the mark, so nothing
            // is dirtied and nothing written differs.
            let quoteStart = Self.quoteBoundary(in: plain)
            let reopened = NSMutableAttributedString(attributedString: opened)
            if let quoteStart {
                reopened.addAttribute(.fwQuote, value: true,
                                      range: NSRange(location: quoteStart, length: reopened.length - quoteStart))
            }
            body = reopened
            parentThreadId = m.threadId
            // The draft's own account is its thread's: what Send and Archive archives in, if it is a reply.
            replyTargetAccountId = m.accountId
            if m.hasAttachments, readOnlyDraftNotice == nil {
                readOnlyDraftNotice = await loadDraftAttachments(messageID: m.id, accountId: m.accountId,
                                                                 photos: openedPhotos, photoBytes: openedPhotoBytes,
                                                                 store: store)
            }
            // The address the draft was WRITTEN from, recovered from its own From header. Without
            // this the picker resets to the primary on reopen, and the first autosave rewrites the
            // whole draft — `updateDraft` replaces Gmail's copy — so an alias draft silently became a
            // primary one after a single keystroke (review I2, 2026-09-23).
            draftFromHeader = m.sender
            if let sender = m.sender, let restored = Self.identity(matching: sender, in: identities) {
                selectedIdentity = restored
                signatureHTML = SignatureChoice.usable(restored.signatureHTML)
            }
            // Resolved in the draft's own account (GRE-512): Gmail draft ids are per account, and a
            // draft resolved through another account's listing would autosave and send over THAT
            // account's draft.
            //
            // Retried, and an id that still cannot be found blocks saving and sending outright (final
            // review, C2): with no id, a save would CREATE a second draft, and sending that would leave
            // the original in Drafts, a live copy of a message that has already gone out.
            //
            // Its own threading headers (GRE-512 Task 6) are read ALONGSIDE the id (fix 1, M4), so
            // the window waits for the slower of the two, not both. A read-only draft (one whose
            // attachments could not all be loaded, GRE-545) is never written and is sent exactly as Gmail holds it, so it needs
            // neither its headers nor a signature decision: unchanged, and never asked for.
            let readOnly = isReadOnlyDraft
            async let headerRead: ThreadingHeaders? = readOnly
                ? nil : draftThreadingHeaders(messageID: m.id, accountId: m.accountId)
            draftId = await resolveExistingDraftID()
            draftSaveError = draftId == nil ? Self.draftNotFoundMessage : nil
            let headers = await headerRead
            // Sent exactly as Gmail holds it, so the window must not offer a signature it will not
            // send (final review, M1): the control is disabled, and now also off.
            guard !readOnly else { includeSignature = false; return }
            // Every later write of it (autosave, close, discard, the write before a send) carries
            // these, so a reply stays a reply. Unknown after a failed read: none for now; a save
            // re-reads them first (final review, M3), and so does `send()` before ANY write; it fails
            // visibly only when they are still unreadable and the write's only purpose is the
            // signature (an edit is written regardless).
            threadingHeadersUnknown = headers == nil
            replyInReplyTo = headers?.inReplyTo
            replyReferences = headers?.references ?? []
            let choice = reopenedSignatureChoice(plain: plain, html: stored?.html, quoteStart: quoteStart,
                                                 headers: headers)
            includeSignature = choice.include
            if let cut = choice.cut {
                // The signature the draft already holds comes OUT of the editor (founder, 2026-09-27,
                // final review M5/M6) and is put back by `ComposeAssembly` at send, verbatim, from the
                // address's own signature HTML. Kept as editable text, a rich signature (table, logo)
                // went out as plain lines after any edit, and a line typed below it doubled it on the
                // next reopen. The signature block under the body is now its only copy on screen.
                let trimmed = NSMutableAttributedString(attributedString: body)
                trimmed.deleteCharacters(in: cut)
                body = trimmed
                // Gmail's own parts, so Discard writes back exactly what it held (its photos go with it,
                // under the same Content-IDs: `importPhotos` keeps them).
                reopenedOriginal = OutgoingBody(html: stored?.html ?? "", text: stored?.plain ?? "")
                cutSignatureHTML = signatureHTML
                gmailHoldsReopenedCopy = true
            }
        }
    }

    /// The reopened draft exactly as Gmail held it, kept only when its signature was cut out of the
    /// editor: Discard writes THIS back, since the editor no longer holds the whole of it.
    private var reopenedOriginal: OutgoingBody?
    /// The signature `prefill` cut out of the editor, as detected (the address's `signatureHTML` at
    /// open), or nil when nothing was cut.
    private var cutSignatureHTML: String?
    /// True while Gmail's copy of a reopened, cut draft is still EXACTLY the one read at open (final
    /// review, concern 4, condition 3). Set at the cut; cleared when any write to the draft is
    /// ATTEMPTED (a write that throws, a timeout say, may still have landed); set again only by a
    /// successful Discard write-back of `reopenedOriginal`. Deliberately not derived from
    /// `lastSaved`: edit, autosave, edit back, autosave leaves `lastSaved == prefilled` while Gmail
    /// holds the unsigned editor form.
    private var gmailHoldsReopenedCopy = false
    /// Set when `writeOutgoing` is ATTEMPTED on a reopened draft (final review, round 3): Gmail's copy
    /// may now hold the ASSEMBLED message, signature included, while `lastSaved` and `prefilled`
    /// describe the editor. Until an editor-form save succeeds, `send()` treats the draft as edited, so
    /// a retry after a failed enqueue rewrites it, and Signature switched off really goes out unsigned.
    private var gmailMayHoldAssembledCopy = false

    /// Whether Send can hand Gmail's copy of a reopened draft to the outbox untouched, with no write
    /// (final review, concern 4). An Undo-left draft reopened and sent again without a change: Gmail's
    /// copy already IS the signed message, with its rich formatting, its quoted original's HTML and
    /// its headers, and rewriting it from the plain editor would only flatten it (and, with the
    /// headers unreadable, block it). ALL of:
    /// 1. an editable reopened draft;
    /// 2. `prefill` cut a signature (`.atEnd`), so Gmail's copy is signed where the send would sign it;
    /// 3. Gmail's copy is still the one read at open (`gmailHoldsReopenedCopy`);
    /// 4. Signature is still on (off must write: N1);
    /// 5. nothing changed: `liveSnapshot() == prefilled` (fields, attachments, From alias);
    /// 6. the signature to insert is the one Gmail's copy holds: the address's signature is still the
    ///    one detected, and it is in the stored HTML verbatim (a new logo with the same words cuts the
    ///    same text, but must be written).
    private var sendsReopenedCopyAsItStands: Bool {
        guard isEditingExistingDraft, !isReadOnlyDraft,
              let cut = cutSignatureHTML,
              gmailHoldsReopenedCopy,
              includeSignature,
              liveSnapshot() == prefilled,
              signatureHTML == cut,
              reopenedOriginal?.html.contains(cut) == true
        else { return false }
        return true
    }

    /// Whether to sign a reopened draft at send, and what to cut out of its editor (GRE-512 Task 6,
    /// fixes 1-2, final review M5/M6). In order:
    /// 1. **It already ends with the signature** (Undo Send leaves the ASSEMBLED message in Drafts,
    ///    and `assemble` writes the signature last above the quote): cut it out and sign, so
    ///    `ComposeAssembly` puts the address's real signature back, verbatim, in the same place.
    /// 2. **It holds the signature, but not at the end** (a line typed below it), **or its stored HTML
    ///    does** (a draft written in Gmail): not signed again, and left in the text, because where
    ///    the signature ends and the user's words begin cannot be told exactly. Never doubled.
    /// 3. **Headers unknown: no.** It is not known whether this is a reply.
    /// 4. **A reply (or forward) whose quote cannot be found again: no** (I1). The signature would go
    ///    out below the quoted original, reading as the quoted person's. Visibly unsigned is the lesser
    ///    failure.
    /// 5. Otherwise the signature setting, with `isReplyDraft` saying whether it is a reply or a forward
    ///    (its In-Reply-To, or a "Fwd:" subject: GRE-518 item 8).
    ///
    /// The user can still switch it on or off by hand in every case.
    private func reopenedSignatureChoice(plain: String, html: String?, quoteStart: Int?,
                                         headers: ThreadingHeaders?) -> (include: Bool, cut: NSRange?) {
        if let signature = signatureHTML {
            let typed = quoteStart.map { (plain as NSString).substring(to: $0) } ?? plain
            switch ComposeAssembly.signatureMatch(in: typed, signatureHTML: signature) {
            case .atEnd(let cut): return (true, cut)
            case .inside: return (false, nil)
            case nil: break
            }
            if let html, ComposeAssembly.htmlHoldsSignature(html, signatureHTML: signature) { return (false, nil) }
        }
        guard let headers else { return (false, nil) }
        let isReply = Self.isReplyDraft(headers, subject: subject, plain: plain, quoteFound: quoteStart != nil)
        if isReply, quoteStart == nil { return (false, nil) }
        return (signatureRule(for: selectedIdentity?.email).includesSignature(isReply: isReply), nil)
    }

    /// True when a reopened draft's own threading headers could not be read (GRE-512 Task 6 fix 1,
    /// M2). Its writes would carry none, so each save reads them again first (final review, M3), and
    /// `send()` does too before any write. Still unreadable, a write whose only purpose is the
    /// signature fails the send visibly (fix 2) rather than strip them from Gmail's copy; an edit is
    /// written without them.
    private var threadingHeadersUnknown = false

    /// Tries once more for a reopened draft's headers still unknown; adopts them on success. The one
    /// place both `saveDraftNow` and `send()` do it. True when they are known afterwards.
    private func rereadUnknownThreadingHeaders() async -> Bool {
        guard threadingHeadersUnknown else { return true }
        guard case .editDraft(let messageID, let accountId) = intent,
              let headers = await draftThreadingHeaders(messageID: messageID, accountId: accountId)
        else { return false }
        threadingHeadersUnknown = false
        replyInReplyTo = headers.inReplyTo
        replyReferences = headers.references
        return true
    }

    /// How many times a reopened draft's threading headers are asked for: the first try plus one retry.
    static let threadingHeaderAttempts = 2
    /// The pause before each retry of a reopened draft's id or headers (fix 1, M4): an immediate
    /// retry mostly hits the same transient failure. One value for both reads.
    static let draftReadRetryDelay: Duration = .milliseconds(200)
    private static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "compose")

    /// A failed draft write, logged so the next one says why. Public: only the HTTP status and Gmail's
    /// one-word `reason` (or the error's type). Gmail's message can quote what was sent (an address,
    /// say), so the full description is private.
    static func logWriteFailure(_ what: String, _ error: Error) {
        let described = String(describing: error)
        log.error("\(what, privacy: .public): \(writeFailureSummary(described), privacy: .public); \(described, privacy: .private)")
    }

    /// "HTTP 400 failedPrecondition", or the error's case name when it is not Gmail's HTTP error.
    nonisolated static func writeFailureSummary(_ described: String) -> String {
        LogSummary.failure(described)
    }

    /// A reopened draft's In-Reply-To and References, read in the draft's own account (GRE-512 Task
    /// 6), or nil when the read still fails after one retry. At open, nil blocks nothing: the draft
    /// opens, and an edit still saves and sends in its own thread (`parentThreadId`), without the
    /// headers. At Send, nil blocks a write whose only purpose is the signature (fix 2): that send
    /// fails with `threadingUnknownMessage`, which says what to do. Every failure is logged.
    private func draftThreadingHeaders(messageID: String, accountId: String) async -> ThreadingHeaders? {
        var lastError: (any Error)?
        for attempt in 0..<Self.threadingHeaderAttempts {
            if attempt > 0 { try? await Task.sleep(for: Self.draftReadRetryDelay) }
            do { return try await composing.threadingHeaders(messageID: messageID, accountId: accountId) }
            catch { lastError = error }
        }
        // Status only in public: Gmail's text can quote an address (GRE-580 review I1).
        // Unwrapped first: a description of the Optional would read "Optional(...)".
        let described = lastError.map { String(describing: $0) } ?? "no error"
        Self.log.error("Edit Draft: couldn't read the draft's threading headers, so it is saved and sent without In-Reply-To/References: \(LogSummary.failure(described), privacy: .public); \(described, privacy: .private)")
        return nil
    }

    /// The threading headers every write of this message carries: a reply's, a reopened draft's own,
    /// and none for a new message or a forward (a forward starts a new conversation).
    private var threadingHeaders: ThreadingHeaders {
        switch intent {
        case .reply, .replyAll, .editDraft:
            return ThreadingHeaders(inReplyTo: replyInReplyTo, references: replyReferences)
        case .new, .forward, .forwardAsAttachment:
            return .none
        }
    }

    /// The Gmail draft id of the draft this compose reopened, asked for up to `draftResolveAttempts`
    /// times in the draft's own account, or nil. Nil for every other intent: only `.editDraft` names
    /// an existing draft.
    private func resolveExistingDraftID() async -> String? {
        guard case .editDraft(let messageID, _) = intent else { return nil }
        for attempt in 0..<Self.draftResolveAttempts {
            if attempt > 0 { try? await Task.sleep(for: Self.draftReadRetryDelay) }
            if let id = try? await composing.resolveDraftID(messageID: messageID, accountId: sendingAccountId) {
                return id
            }
        }
        return nil
    }

    /// The text to quote back: what the message DISPLAYED. Its plain part when that says the same as
    /// its HTML (keeping the plain part's own line breaks and "> " levels), otherwise the HTML's
    /// displayed text (security review M1, 2026-10-02: a sender can make the plain part differ from
    /// what was shown, and a folded quote would re-send it unseen). An HTML-only message quotes its HTML.
    ///
    /// `BodyFetcher` stores `plain` exactly as the MIME gave it, with no fallback, so an HTML-only
    /// message had NOTHING to quote: the reply went out with an attribution line above an empty
    /// quote and the recipient lost every trace of what was being answered. Four of the 90 bodies in
    /// the founder's own store are like that (measured 2026-09-23) — mostly transactional mail, but
    /// not only.
    ///
    /// Derived at READ time rather than at ingest on purpose: fixing it in `BodyFetcher` would help
    /// only messages fetched after the change and would need a resync to repair the rest, whereas
    /// this repairs every message already on disk.
    static func quotableBody(_ body: MessageBody?) -> String {
        guard let body else { return "" }
        let plain = body.plain ?? ""
        guard let html = body.html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return plain }
        // What the reader was SHOWN (security review M1, 2026-10-02; founder: quote what was displayed).
        // The plain part is kept when it says the same thing, for its own line breaks and "> " levels;
        // when it says something else (a sender can make it differ), the displayed text is quoted.
        let shown = PlainText.quotable(html: html)
        if plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return shown }
        return PlainText.saysTheSame(plain, as: shown) ? plain : shown
    }

    /// What actually goes out: what the user typed, then their signature, then the quoted original
    /// (GRE-199). `ComposeAssembly` holds the ordering rule and the reason the last two never pass
    /// through the editor's serialiser.
    func outgoingBody() -> OutgoingBody {
        // Nothing to insert means nothing to split. Load-bearing rather than an optimisation: the
        // split boundary sits mid-paragraph (the blank line the user types into), so serialising the
        // halves separately yields one more empty paragraph than serialising the whole. With no
        // signature this path must be byte-identical to what every reply sent before GRE-199 produced,
        // and `testWithNoSignatureTheReplyIsByteIdenticalToSerialisingTheWholeEditor` caught it not
        // being so.
        guard let signature = signatureToAdd else {
            return OutgoingBody(html: RichTextHTML.html(from: body),
                                text: RichTextHTML.plainText(from: body))
        }
        let split = RichTextHTML.splitAtQuote(body)
        let typed = OutgoingBody(html: RichTextHTML.html(from: split.typed),
                                 text: RichTextHTML.plainText(from: split.typed))
        let quoted = split.quoted.map {
            OutgoingBody(html: RichTextHTML.html(from: $0), text: RichTextHTML.plainText(from: $0))
        }
        return ComposeAssembly.assemble(typed: typed, signatureHTML: signature, quoted: quoted)
    }

    /// The signature `outgoingBody` adds at send time, or nil when it adds none. One answer for the
    /// body and for Edit Draft's "is there anything to write before sending" (GRE-512 Task 6).
    private var signatureToAdd: String? { includeSignature ? signatureHTML : nil }

    /// Enqueues to the durable outbox rather than sending synchronously (GRE-297): the outbox
    /// owns the actual `drafts.send` (idempotent, so it is safe to retry after a crash/network drop
    /// mid-send), so `send()` only needs to get the message durably queued. `.queued` is the new
    /// terminal state; the outbox flush (triggered by `syncNow`, see GRE-297's Task 5) does the real send.
    /// Send, then archive the thread this reply belongs to (another Mac mail app's Send and Archive).
    ///
    /// The archive is NOT performed here and is not queued with the send. It is recorded on the model
    /// and carried out by the sheet's host once the send is durably queued, so a send that fails to
    /// QUEUE leaves the thread exactly where it was.
    ///
    /// That is the whole of the guarantee, and worth stating precisely: the archive fires on
    /// `.queued`, not on delivery. A `drafts.send` that fails permanently hours later leaves the
    /// conversation archived. That follows from having a durable outbox at all — the send is a
    /// promise once queued — and the Outbox pane is where such a failure surfaces.
    /// The thread is recorded BEFORE the send and cleared if the send does not reach `.queued`, and
    /// that order is load-bearing. `send()` awaits again AFTER publishing `.queued` (it retries any
    /// remembered draft deletes), so SwiftUI can run the host's `.onChange` inside that window: recording the
    /// thread afterwards would hand the host a nil about half the time, and Send and Archive would
    /// look like it forgot to archive.
    public func sendAndArchive() async {
        // Its own in-flight guard, not `send()`'s. A second tap reaches `send()`, takes ITS early
        // return, sees `.sending` and clears the thread the first tap recorded — so the first send
        // reaches `.queued` with nothing to archive. `.disabled` on the button only closes that after
        // a render pass, which is why `send()` carries the same guard (review I5, 2026-09-23).
        // `!isMovingAccount` (fix round 1, C2) so this never records an archive target for a send
        // `send()` is about to refuse anyway.
        guard !isMovingAccount, sendState != .sending else { return }
        archiveOnSendThreadID = archiveTarget
        archiveOnSendAccountID = replyTargetAccountId
        await send()
        if sendState != .queued { archiveOnSendThreadID = nil; archiveOnSendAccountID = nil }
    }

    // MARK: Forgotten-attachment warning (GRE-575)

    /// Which send the "nothing is attached" alert is holding back, or nil when no alert is up.
    public enum PendingSend: Equatable, Sendable { case send, sendAndArchive }
    public private(set) var attachmentPrompt: PendingSend?
    /// Set by Send Anyway: the question is asked once per window, so a retry after a failed send is not
    /// asked again.
    private var attachmentWarningAnswered = false

    /// The user's own words talk about an attachment and nothing is attached. Only the text before the
    /// quote is read; the signature is not in the editor at all (joined at send time).
    var shouldWarnAboutAttachment: Bool {
        guard !attachmentWarningAnswered, !hasUserAttachment else { return false }
        return AttachmentMention.mentions(in: scannableTypedText)
    }

    /// Something the USER attached: a file, or a picture in their own text above the quote. Not every
    /// outgoing attachment: a reply carries the quoted email's pictures along (GRE-550), and counting
    /// those meant a reply to any email with a picture in it never warned (live, Mac mini, 2026-11-09).
    var hasUserAttachment: Bool {
        !attachments.isEmpty || !RichTextHTML.inlineImages(in: RichTextHTML.splitAtQuote(body).typed).isEmpty
    }

    /// The text before the quote, minus the signature when the editor holds it. A reopened draft keeps
    /// its signature in the editor when text follows it (`.inside`), or when it is no longer the
    /// address's own (then it cannot be found, and is scanned). Answers typed between quoted lines
    /// are after the first quote mark and are never scanned (ruling M2).
    var scannableTypedText: String {
        let typed = RichTextHTML.splitAtQuote(body).typed.string
        guard let signature = signatureHTML else { return typed }
        let range: NSRange?
        switch ComposeAssembly.signatureMatch(in: typed, signatureHTML: signature) {
        case .atEnd(let cut): range = cut
        case .inside(let r): range = r
        case nil: range = nil
        }
        guard let range else { return typed }
        return (typed as NSString).replacingCharacters(in: range, with: "\n")
    }

    /// What the Send buttons call. Asks first when the warning applies, else sends as before.
    public func requestSend(archiving: Bool) async {
        guard canSend else { return }
        // With nobody to send to, `send()` says so; asking about attachments first would be beside the point.
        if hasRecipient, shouldWarnAboutAttachment {
            attachmentPrompt = archiving ? .sendAndArchive : .send
            return
        }
        if archiving { await sendAndArchive() } else { await send() }
    }

    /// Send Anyway. Synchronous so the alert's own dismissal (which clears the prompt) cannot run
    /// between the tap and the send: the window takes the answer here, then performs it.
    public func takeAttachmentPrompt() -> PendingSend? {
        defer { attachmentPrompt = nil }
        guard let pending = attachmentPrompt else { return nil }
        attachmentWarningAnswered = true
        return pending
    }

    public func perform(_ pending: PendingSend) async {
        if pending == .sendAndArchive { await sendAndArchive() } else { await send() }
    }

    public func confirmAttachmentPrompt() async {
        if let pending = takeAttachmentPrompt() { await perform(pending) }
    }

    public func cancelAttachmentPrompt() { attachmentPrompt = nil }

    public func send() async {
        // `!isMovingAccount` (fix round 1, C2): a send while an account switch is still moving a draft
        // could enqueue under the OLD account a moment before the move finishes adopting the NEW one --
        // a live duplicate of a message already on its way. Refuse outright; the picker and the Send
        // button are disabled together for exactly this reason, but the model refuses on its own too.
        guard !isMovingAccount, sendState != .sending else { return }   // a double-tapped Send must not enqueue twice
        sendsRunning += 1
        defer { sendsRunning -= 1 }
        // Promoted item 3 (fix round 2): wait for a FIRST autosave create already in flight, even
        // with no account switch involved. Without this, send() could see `draftId` still nil, take
        // the create-and-send path, and then have the
        // autosave create land afterward and adopt itself as an orphan -- a live, unsent-looking copy
        // of a message that has, in fact, already gone out (a second-send risk if it is later reopened
        // and sent again).
        await waitForNoSaveInFlight()
        guard !isMovingAccount, sendState != .sending else { return }   // re-check: either could have changed while waiting
        // GRE-293: reject an over-limit payload up front, so the user sees a clear error now instead of
        // a doomed background send that Gmail would bounce later. Guards the in-memory attachment total.
        if let tooLarge = attachmentSizeNotice {
            fail(tooLarge)
            return
        }
        // Nobody to send to (review 2026-12-18, compose #4): Gmail takes the draft and then refuses the
        // send, by which time the window has closed saying "Message sent.".
        guard hasRecipient else {
            fail(Self.noRecipientMessage)
            return
        }
        // GRE-198: which version goes out is the user's to say first.
        if draftConflict != nil {
            fail(Self.draftConflictSendMessage)
            return
        }
        // Which address this goes from must be known first (review 3-compose-send #3): one more read,
        // and while it still fails, nothing is sent rather than a message from the wrong address.
        if identitiesUnavailable {
            await reloadIdentitiesIfUnavailable()
            if identitiesUnavailable {
                fail(Self.fromUnavailableMessage)
                return
            }
            guard !isMovingAccount, sendState != .sending else { return }
        }
        sendState = .sending
        // Cancelled HERE (fix round 3, item 5), not after the outbox round trip below: this is the
        // moment `isSendCommitted` becomes true, and `outbox.enqueue`/`enqueueExistingDraft` can be
        // slow (large attachments, a slow network). Leaving the autosave timer armed across that await
        // let it fire mid-flight and create or update a draft this function has already stopped
        // watching for -- an orphan that looks like an unsent copy of a message already on its way,
        // and a second-send risk if it is ever reopened. Cancelling before the wait closes that window;
        // the `isSendCommitted` guard added to `saveDraftNow()` this same round is the second layer, for
        // an autosave call that had already passed its own guards and started before this cancel ran.
        autosaveTask?.cancel()
        // Both recorded BEFORE anything can publish `.queued`, so the host reading them from its
        // `.onChange` cannot catch a half-set state. `queuedEntryID` is the one value that cannot be
        // hoisted, because the outbox returns it — but it is assigned by the same statement that
        // precedes `.queued`, so no window exists for it either.
        queuedHoldSeconds = undoSendDelay
        // The hold starts HERE, before the createDraft round trip. The window the user is OFFERED
        // starts later, when the coordinator arms it, so the offer can outlast the hold by that
        // latency: Undo can be on screen for a message the flusher is already free to send. That is
        // reported honestly when pressed ("Too late to undo") rather than papered over.
        let hold = undoSendDelay > 0 ? Date().addingTimeInterval(undoSendDelay) : nil
        // C4's retry of an older copy that could not be deleted earlier (an account move's old draft)
        // is NOT here, before the queueing (GRE-518 item 3). It used to be, and on a slow or dead
        // network Send waited out a cleanup request before the message reached the outbox. Both
        // queueing paths below retry right after `.queued`, which is before the message goes out when
        // Undo Send holds it; with the hold at 0 the outbox may already be sending, which is harmless
        // (the leftover lives in the OLD account and is never the message sent) and `finalizeOnClose`
        // retries again (review 2026-09-28, C4). A failure there never blocks the send.
        do {
            if case .editDraft = intent {
                // C2: one more try at the id before refusing. Never a create: see `draftSaveError`.
                if draftId == nil {
                    draftId = await resolveExistingDraftID()
                    if draftId != nil { draftSaveError = nil }
                }
                guard let id = draftId else {
                    draftSaveError = Self.draftNotFoundMessage
                    fail(Self.draftNotFoundMessage)
                    return
                }
                // Changed in Gmail (GRE-198): the write below would replace that version, and an
                // unedited one would send it, which is not what is on screen. Either way, ask first.
                if await gmailChangedDraft(id, accountId: sendingAccountId) {
                    fail(Self.draftConflictSendMessage)
                    return
                }
                // A reopened draft is written with `outgoing()`, the same builder as every other send
                // (GRE-512 Task 6): its own threading headers, the parsed recipients, and the
                // signature through `ComposeAssembly`. It does not sign twice: a draft Undo Send left
                // behind holds the signature, and `prefill` cuts it out of the editor and switches
                // Signature on, so `ComposeAssembly` puts it back once, verbatim (final review, M5).
                // Unchanged since then, it is not written at all (`sendsReopenedCopyAsItStands`).
                //
                // Written only when Gmail's copy differs from what would be sent: the screen differs
                // from the last write (or, before any, the prefilled draft), or a signature is to be
                // added (which includes every reopened draft whose signature `prefill` cut out, so it
                // goes back verbatim). Otherwise Gmail's copy already IS the message, headers included,
                // since that is where they were read from, and rewriting it from the plain-text editor
                // would only lose its formatting. The write must SUCCEED
                // before anything is queued (final review, C1). A read-only draft (attachments) is
                // never written: it is sent exactly as Gmail holds it.
                // Decided BEFORE any header re-read (final review, concern 4): no write, so no header
                // can be stripped, and a transient header failure does not block it.
                if !isReadOnlyDraft, !sendsReopenedCopyAsItStands {
                    // `edited` includes Signature switched off after `prefill` cut one (N1,
                    // `Snapshot.cutSignatureOff`): Gmail's copy still holds it.
                    // `rewriteAfterConflict`: Keep Mine was chosen and has not landed yet, so Gmail holds the
                    // version the user turned down; sent as it stands, that is what would go (GRE-198).
                    let edited = liveSnapshot() != (lastSaved ?? prefilled) || gmailMayHoldAssembledCopy
                        || rewriteAfterConflict
                    // Headers still unknown: read once more before ANY write, since a write replaces a
                    // copy that may hold them. For a signature-only write, still unreadable fails the
                    // send and says what to do: dropping the signature the user asked for, or the
                    // thread, without a word is not an option (fix 2). An EDIT is written regardless,
                    // as it always has been (the brief's "proceed with none"): the words on screen are
                    // what must go out.
                    if signatureToAdd != nil || edited {
                        let headersKnown = await rereadUnknownThreadingHeaders()
                        if !headersKnown, !edited {
                            fail(Self.threadingUnknownMessage)
                            return
                        }
                        guard await writeOutgoing(outgoing(), intoDraft: id) else {
                            fail(Self.draftFlushFailedMessage)
                            return
                        }
                    }
                }
                try await queueExistingDraft(id, threadId: parentThreadId, toSummary: to, subject: subject, hold: hold)
                return
            }
            let message = outgoing()
            if let id = draftId {
                if await gmailChangedDraft(id, accountId: sendingAccountId) {
                    fail(Self.draftConflictSendMessage)
                    return
                }
                // GRE-512 Task 5: a new message, reply or forward that already has an autosaved draft is
                // sent AS that draft. It used to be sent by `enqueue` (a SECOND Gmail draft, created and
                // sent by the outbox) and the autosave draft deleted afterwards, best-effort: when that
                // delete failed (the network dropped just before Send), the window had closed and a full
                // copy of the sent message stayed in Drafts, one click from being sent twice. Now there
                // is one draft and `drafts.send` consumes it, so no delete exists to fail.
                //
                // It is written with exactly what `enqueue` would have sent first, and that write must
                // SUCCEED before anything is queued (final review, C1): the outbox sends Gmail's copy,
                // which otherwise holds the last autosave, not what is on screen. A message sent with
                // the wrong words cannot be taken back; a refused send loses nothing.
                guard await writeOutgoing(message, intoDraft: id) else {
                    fail(Self.draftFlushFailedMessage)
                    return
                }
                try await queueExistingDraft(id, threadId: message.threadId, toSummary: message.to,
                                             subject: message.subject, hold: hold)
                return
            }
            // No draft on the server yet (Send before the first autosave): create-and-send.
            queuedEntryID = try await outbox.enqueue(to: message.to, cc: message.cc, bcc: message.bcc,
                                                     subject: message.subject, text: message.text, html: message.html,
                                                     attachments: message.attachments, inReplyTo: message.inReplyTo,
                                                     references: message.references, threadId: message.threadId,
                                                     sendAfter: hold, from: message.from, accountId: sendingAccountId)
            sendState = .queued
            releaseStagedFiles()   // GRE-293: the outbox holds the message now
            // C4: a move's old copy that still could not be deleted gets one more try now the message is
            // on its way. The message itself never needs one: it was never a draft here, or it was the
            // draft the outbox just took.
            await retryPendingDraftDeletes()
        } catch {
            fail(error.localizedDescription)
        }
    }

    /// Sets `.failed(message)`, the one way this model fails a SEND. If the window has already closed
    /// (`finalizeOnClose` ran), nothing on screen can show it any more, so it is also handed to
    /// `onFailedAfterClose` (GRE-512 final review, M7), which the host routes to the coordinator's
    /// status line. `savedInDrafts` says whether a Gmail draft holds the message.
    ///
    /// A failed account MOVE does not come here (GRE-518 item 4): it is `moveNotice`. That is also what
    /// retired the `reportsAfterClose` flag this used to take, which existed only to keep a failed
    /// move from being reported as a message not sent.
    private func fail(_ message: String) {
        sendState = .failed(message)
        if windowClosed { onFailedAfterClose?(message, draftId != nil) }
    }

    /// Set by `finalizeOnClose`: the window is gone, so a failure from here on reaches nobody unless
    /// it is reported through `onFailedAfterClose`.
    private(set) var windowClosed = false
    /// Called for a failure that lands after the window closed: (the failure, whether the message is
    /// in Drafts). Set by the host (`ComposeSheetHost`); nil in tests that do not look.
    public var onFailedAfterClose: ((String, Bool) -> Void)?
    /// Called once the close's own work is done (saved, deleted, or nothing to do), so the mailbox
    /// re-reads the list and the open conversation (live, 2026-10-16). Handed to the model like
    /// `onFailedAfterClose`, and for the same reason: Don't Save closes the window BEFORE it discards,
    /// so the window's draft-saved observer is gone by the time the draft is deleted, and the
    /// discarded draft stayed listed until the user clicked. Nil in tests that do not look.
    public var onClosed: (() -> Void)?

    static let noRecipientMessage = "Add at least one complete email address in To, Cc or Bcc to send this message."
    static let threadingUnknownMessage = "Couldn't reach Gmail to keep this message in its conversation, "
        + "so it was not sent. Try again, or turn Signature off to send it now (it may then reach the "
        + "recipient as a new conversation)."
    static let draftFlushFailedMessage = "Couldn't save your latest changes to this draft, so it was not "
        + "sent. Your text is still here; try Send again."

    /// Hands a draft that already holds the message to the outbox, which `drafts.send`s it in its own
    /// account (`sendingAccountId`). The one tail of both "send an existing draft" paths above, the
    /// reopened draft and the autosaved one: the outbox consumes the draft, so nothing here deletes it.
    private func queueExistingDraft(_ id: String, threadId: String?, toSummary: String, subject: String,
                                    hold: Date?) async throws {
        queuedEntryID = try await outbox.enqueueExistingDraft(draftId: id, threadId: threadId,
                                                              toSummary: toSummary, subject: subject,
                                                              sendAfter: hold, accountId: sendingAccountId)
        sendState = .queued
        releaseStagedFiles()   // GRE-293: the outbox holds the message now
        // Same C4 retry as the create-and-send path: only ever a move's old copy, never this draft.
        await retryPendingDraftDeletes()
    }

    /// Everything a send of a new message, reply or forward puts on the wire, built in ONE place
    /// (GRE-512 Task 5) so the two ways it can go out -- create-and-send (`enqueue`), and the
    /// autosaved draft updated and then sent as itself -- cannot drift apart. `to`/`cc`/`bcc` stay as
    /// typed; each path turns them into recipients with `AddressParser.recipients`.
    private struct Outgoing {
        let to: String, cc: String, bcc: String, subject: String
        let text: String?, html: String?
        let attachments: [ComposeAttachment]
        let inReplyTo: String?, references: [String], threadId: String?
        let from: String?
    }

    /// Also what a reopened draft's write before sending holds (GRE-512 Task 6), so a reopened reply
    /// keeps its headers and a reopened draft is signed by the same assembly as everything else.
    private func outgoing() -> Outgoing {
        let assembled = outgoingBody()
        // `prefill` has ALREADY applied the `Fwd:` prefix for `.forwardAsAttachment`, so it goes out
        // with the subject as it stands. `.forward` prefixes here instead, which is a difference worth
        // keeping visible: prefixing twice is the mistake this arrangement prevents.
        let subject: String
        if case .forward = intent { subject = Self.forwardSubject(self.subject) } else { subject = self.subject }
        let threadId: String?
        switch intent {
        case .reply, .replyAll: threadId = replyThreadId ?? parentThreadId
        // A reopened draft stays in the thread it was saved in, as every write of it always has.
        case .editDraft: threadId = parentThreadId
        // A forward starts a new conversation, like a new message.
        case .new, .forward, .forwardAsAttachment: threadId = nil
        }
        let threading = threadingHeaders
        return Outgoing(to: to, cc: cc, bcc: bcc, subject: subject, text: assembled.text, html: assembled.html,
                        attachments: outgoingAttachments,
                        inReplyTo: threading.inReplyTo, references: threading.references,
                        threadId: threadId, from: outgoingFrom)
    }

    /// The write just before a draft is sent as itself (an autosaved one, GRE-512 Task 5, or a reopened
    /// one, Task 6): `message`, in full, into draft `id` in `sendingAccountId`. True only when Gmail's copy now holds it. Holds the save slot like any
    /// other draft write, so a close waiting on `waitForNoSaveInFlight` waits for this too.
    private func writeOutgoing(_ message: Outgoing, intoDraft id: String) async -> Bool {
        isSavingDraft = true
        gmailHoldsReopenedCopy = false
        if isEditingExistingDraft { gmailMayHoldAssembledCopy = true }
        defer { endDraftWrite() }
        do {
            let written = try await composing.updateDraft(id: id, to: AddressParser.recipients(message.to),
                                            cc: AddressParser.recipients(message.cc),
                                            bcc: AddressParser.recipients(message.bcc),
                                            subject: message.subject, text: message.text, html: message.html,
                                            attachments: message.attachments, threadId: message.threadId,
                                            from: message.from, inReplyTo: message.inReplyTo,
                                            references: message.references, accountId: sendingAccountId)
            writtenMessageID = written.messageId
            rewriteAfterConflict = false
        } catch {
            return false
        }
        // Gmail's copy is now the assembled message (signature, and for a reply its headers), not the
        // editor's form, so `lastSaved` no longer describes it. Forgotten, so that if the enqueue after
        // this fails, the next save compares against `prefilled`: a NEW message (dirty against it)
        // has its editor form written back on close; an UNEDITED reopened draft does not, which is
        // harmless, since the next reopen finds the signature and cuts it. The next Send of a
        // reopened draft always rewrites (`gmailMayHoldAssembledCopy`).
        lastSaved = nil
        return true
    }

    /// Attach the whole original message as a `.eml` (forward as attachment).
    ///
    /// Through `rawData` and never `rawSource`: the viewer's decode is lossy ON PURPOSE, because
    /// showing mojibake beats showing nothing, and the same loss applied to an attachment would
    /// corrupt every 8-bit header and non-ASCII part before the recipient's client ever parsed it.
    ///
    /// Best-effort, like the forward re-attach below. A failure leaves an empty forward with the
    /// right subject rather than refusing to open a compose window, and the user can see for
    /// themselves that nothing is attached.
    ///
    /// `accountId` is the forwarded message's OWN account (`m.accountId` at the call site), the same
    /// reasoning as `reattachOriginalAttachments` below (GRE-205, final review): this is a READ of an
    /// existing message whose owner is already in hand. On a colliding id, another account's
    /// credentials would attach and SEND the wrong account's message to whoever this is forwarded to.
    private func attachOriginal(messageID: String, accountId: String, subject: String) async {
        guard let data = try? await rawSource.rawData(messageID: messageID, accountId: accountId), !data.isEmpty else { return }
        addAttachments([ComposeAttachment(filename: ForwardedMessageFile.filename(forSubject: subject),
                                          mimeType: ForwardedMessageFile.mimeType,
                                          data: data)])
    }

    /// A reopened draft's own files, downloaded into `attachments` so its writes carry them (GRE-545),
    /// in the draft's OWN account, as for a forward. Returns why the draft must stay read-only instead,
    /// and then loads nothing, so no write can save a partial set:
    /// - its attachments are not on record even after downloading its body again (which records them),
    ///   so what it holds is unknown;
    /// - one cannot be downloaded (a fetch failure, or an inline part Gmail gives no attachment id);
    /// - it has a picture inside its text (`cid:`), which a write from the editor would turn into a
    ///   plain attachment below the message.
    private func loadDraftAttachments(messageID: String, accountId: String, photos: [InlinePhoto],
                                      photoBytes: Set<Data>, store: MailStore) async -> String? {
        var metas = (try? await store.attachments(forMessage: messageID, accountId: accountId)) ?? []
        if metas.isEmpty {
            await bodyFetch.fetchBody(messageID: messageID, accountId: accountId)
            metas = (try? await store.attachments(forMessage: messageID, accountId: accountId)) ?? []
        }
        // Photos inside the text are recorded as attachments too (a named inline part keeps its
        // download chip in the reading pane); they are already in the text, so they are not loaded
        // again as files below it. Known by their bytes, or, for an inline part Gmail gives no id
        // (so no bytes to compare), by being an image when the text has photos.
        guard !metas.isEmpty || !photos.isEmpty else { return Self.attachmentsUnavailableNotice }
        var loaded: [ComposeAttachment] = []
        // Each photo accounts for ONE recorded part (review of the 2026-11-03 merge): a file whose bytes
        // merely equal a photo's (the same picture also attached below, which a web-safe image inserted
        // at Large is, byte for byte) is still a file, and skipping it dropped it from every later write.
        var unclaimed = photoBytes
        for meta in metas {
            if !photos.isEmpty, meta.id.hasPrefix("inline-"), (meta.mimeType ?? "").hasPrefix("image/") { continue }
            guard let data = await attachmentFetch.fetchAttachment(messageID: meta.messageId,
                                                                   accountId: accountId, attachmentID: meta.id)
            else { return Self.attachmentsUnavailableNotice }
            if unclaimed.remove(data) != nil { continue }
            loaded.append(ComposeAttachment(filename: meta.filename ?? "attachment",
                                            mimeType: meta.mimeType ?? "application/octet-stream", data: data))
        }
        attachments = loaded
        return nil
    }

    /// The photos a reopened draft's HTML shows (GRE-546), from the files the body download saved
    /// (`inline_image`), downloading the body once more when one is missing (it saves them), and the
    /// draft's text with them in place. Nil when any photo the HTML shows still cannot be had.
    ///
    /// Each keeps its own Content-ID when it is plain enough to write back into a header and an
    /// attribute, so Gmail's copy and every later write name the same photo; an odd one gets this
    /// app's own.
    private func importPhotos(messageID: String, accountId: String, html: String, store: MailStore,
                              quoting: Bool = false, drawn: Set<String>? = nil) async -> (text: NSAttributedString, photos: [InlinePhoto], bytes: Set<Data>)? {
        let wanted = Set(RichTextImport.contentIDs(in: html, quoting: quoting, drawn: drawn))
        var bytes = Set<Data>()
        func load() async -> [String: InlinePhoto] {
            let files = (try? await store.inlineImages(forMessage: messageID, accountId: accountId)) ?? [:]
            var out: [String: InlinePhoto] = [:]
            for cid in wanted {
                guard let file = files[cid], let data = try? Data(contentsOf: URL(fileURLWithPath: file.filePath)) else { continue }
                let ext = UTType(mimeType: file.mimeType)?.preferredFilenameExtension ?? "jpg"
                let safe = cid.range(of: #"^[A-Za-z0-9._@+$=-]+$"#, options: .regularExpression) != nil
                guard let saved = InlinePhoto(data: data, filename: "image.\(ext)", size: .actual,
                                              contentID: safe ? cid : nil) else { continue }
                bytes.insert(data)
                // Inserted here and sent shrunk: its original is on this Mac, so it opens at the size
                // it was saved at and can still be made larger (founder, 2026-11-03).
                // Only when the draft's own photo is a copy this app made from that original
                // (`PhotoOriginals.load(_:matching:)`), never on the Content-ID alone.
                if safe, let original = PhotoOriginals.load(cid, matching: data),
                   let full = InlinePhoto(data: original, filename: "image.\(ext)",
                                          size: InlinePhoto.size(fitting: max(saved.pixelWidth, saved.pixelHeight)),
                                          contentID: cid) {
                    PhotoOriginals.noteSent(full.data, for: cid)
                    out[cid] = full
                } else {
                    out[cid] = saved
                }
            }
            return out
        }
        var photos = await load()
        if photos.count < wanted.count {
            await bodyFetch.fetchBody(messageID: messageID, accountId: accountId)
            photos = await load()
        }
        let result = RichTextImport.attributed(html: html, photos: photos, quoting: quoting, drawn: drawn)
        guard result.missing.isEmpty else { return nil }
        return (result.text, RichTextHTML.inlineImages(in: result.text), bytes)
    }

    /// The replied-to message, while its files can still be included (GRE-547); nil once they are, and
    /// for every other intent.
    private var originalWithFiles: (id: String, accountId: String)?
    public var canIncludeOriginalAttachments: Bool { originalWithFiles != nil && sendState != .sending }

    /// The replied-to message's files, attached to this reply (GRE-547), through the same download as a
    /// forward's. An ordinary attach, so it schedules the autosave and can be removed chip by chip.
    public func includeOriginalAttachments() async {
        guard let original = originalWithFiles else { return }
        originalWithFiles = nil
        let before = attachments.count
        let failed = await reattachOriginalAttachments(messageID: original.id, accountId: original.accountId, store: store)
        if attachments.count > before { scheduleAutosave() } else if failed { originalWithFiles = original }
    }

    /// Re-attach the original message's files onto a forward (GRE-292). Best-effort: an attachment the
    /// seam can't serve (inline images, a fetch failure) is skipped rather than attached as an empty
    /// file. Filename/mimeType come from the stored metadata; the bytes come from the seam.
    ///
    /// `accountId` is the forwarded message's OWN account (`prefill`'s `m.accountId`): this is a READ
    /// of an existing message whose owner is already in hand, exactly like `ReadingPaneModel`'s reads
    /// (Task 6 fix round 1). A forward reachable from a second account whose
    /// attachments were fetched with the FIRST account's credentials would have Gmail 404 the request
    /// and silently drop every attachment.
    ///
    /// Not the photos the quote already shows in place (GRE-550): a named inline part is listed as an
    /// attachment too, and attaching it again would send it twice. Known by its bytes, or, for an inline
    /// part with no id, by being an image when the quote has photos. True when a download failed.
    @discardableResult
    private func reattachOriginalAttachments(messageID: String, accountId: String, store: MailStore) async -> Bool {
        let metas = (try? await store.attachments(forMessage: messageID, accountId: accountId)) ?? []
        var failed = false
        for meta in metas {
            if !quotedPhotoBytes.isEmpty, meta.id.hasPrefix("inline-"), (meta.mimeType ?? "").hasPrefix("image/") { continue }
            guard let data = await attachmentFetch.fetchAttachment(messageID: meta.messageId,
                                                                   accountId: accountId,
                                                                   attachmentID: meta.id)
            else { failed = true; continue }
            if quotedPhotoBytes.contains(data) { continue }
            attachments.append(ComposeAttachment(filename: meta.filename ?? "attachment",
                                                 mimeType: meta.mimeType ?? "application/octet-stream",
                                                 data: data))
        }
        return failed
    }

    /// The saved bytes of the photos a reply or forward's quote shows in place (GRE-550), so the same
    /// photos are not attached again as files below it.
    private var quotedPhotoBytes = Set<Data>()

    // Attaching or removing a file schedules the autosave, exactly as typing does (GRE-474).
    //
    // Scheduled HERE rather than by another `.onChange` in `ComposeWindow`: the view has one per typed
    // field and simply never got one for attachments, which is a thing a view trigger can be missing
    // without anything noticing. It also keeps the trigger off `ComposeAttachment`'s `Equatable`, which
    // compares the file's `Data` and would be diffed on every keystroke of an unrelated field.
    public func addAttachments(_ new: [ComposeAttachment]) {
        attachments.append(contentsOf: new)
        scheduleAutosave()
    }
    /// This window's copies of large attached files (GRE-293 fix round 1). Made on first use.
    let stagingDirectory = AttachmentStaging.root.appendingPathComponent(UUID().uuidString, isDirectory: true)

    /// Files from the picker or a drop: each read (a large one copied into `stagingDirectory` and
    /// mapped, `ComposeAttachment.reading`), the unreadable skipped, the rest attached.
    public func attachFiles(_ urls: [URL]) {
        let read = urls.compactMap { ComposeAttachment.reading(fileAt: $0, stagingIn: stagingDirectory) }
        if !read.isEmpty { addAttachments(read) }
    }

    /// Deletes every copy this window made: on close, and once the send is committed. What is attached
    /// stays attached (a mapping outlives its file's name), so an Undo Send that brings the message
    /// back still has its files, and a close still saving the draft still has its bytes.
    public func releaseStagedFiles() {
        try? FileManager.default.removeItem(at: stagingDirectory)
    }

    public func removeAttachment(id: UUID) {
        attachments.first { $0.id == id }?.deleteStagedCopy()
        attachments.removeAll { $0.id == id }
        scheduleAutosave()
    }

    /// A recipient field as a DRAFT write sends it: each complete address, formatted as the send path
    /// formats it. A part still being typed ("ali", "bob@") stays in the window but not in Gmail's
    /// copy, because Gmail refuses the whole draft over one header it cannot read (HTTP 400; live,
    /// 2026-11-05: a name typed in To, then a pause for autosave). Sending still reads every part.
    private func parse(_ s: String) -> [String] {
        AddressParser.parse(s).filter { Self.isCompleteAddress($0.email) }.map { AddressParser.format([$0]) }
    }

    /// Whether To, Cc or Bcc holds at least one complete address. Gmail sends a message with only Cc or
    /// only Bcc, so all three count.
    private var hasRecipient: Bool { [to, cc, bcc].contains { !parse($0).isEmpty } }

    /// Something@something.tld, with no spaces: enough that Gmail will take it as a header address.
    static func isCompleteAddress(_ email: String) -> Bool {
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !email.contains(where: \.isWhitespace) else { return false }
        let domain = parts[1]
        return domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".")
    }

    /// Local mirror of the foundation `Composer.replySubject` (FarnsworthUI can't import GmailSync).
    /// Used only by the offline reply-prefill fallback; the online path takes `Re:` from `ReplyContext`.
    static func replySubject(_ subject: String) -> String {
        subject.lowercased().hasPrefix("re:") ? subject : "Re: \(subject)"
    }

    /// Twin of `replySubject`. `.forward` used to route through the foundation's `Composer.forward`,
    /// which applied the `Fwd:` prefix server-side; the outbox builds MIME directly from the fields
    /// handed to `enqueue`, so `ComposeModel` now applies the prefix itself before enqueueing.
    static func forwardSubject(_ subject: String) -> String {
        let lowered = subject.lowercased()
        return (lowered.hasPrefix("fwd:") || lowered.hasPrefix("fw:")) ? subject : "Fwd: \(subject)"
    }

    /// `to` is now populated for every intent (reply/replyAll prefill it from `replyContext`, see
    /// `prefill`), so this is just the parsed editable field.
    private func draftRecipients() -> [String] { parse(to) }

    /// Waiters for the CURRENT `saveDraftNow` write to finish (GRE-512 fix round 1, C1). Resumed, and
    /// cleared, from `saveDraftNow`'s own `defer`, so an account switch that starts while a save is
    /// mid-flight waits its turn rather than reading `draftId` as nil (nothing to move yet) and racing
    /// the very save that is about to fill it in.
    private var saveInFlightWaiters: [CheckedContinuation<Void, Never>] = []

    /// Suspends until no `saveDraftNow` write is in flight; returns immediately when none is.
    ///
    /// A `while`, not an `if` (fix round 3, item 3): resuming a continuation does not run the resumed
    /// code immediately, it schedules it -- so a NEW `saveDraftNow` can start and set `isSavingDraft`
    /// back to `true` in the gap between `saveDraftNow`'s `defer` resuming this waiter and this
    /// function actually getting a scheduler turn to check anything. Re-checking after every resume
    /// means a caller only ever proceeds once it observes the flag TRULY clear, not just "clear at the
    /// moment something last resumed me".
    private func waitForNoSaveInFlight() async {
        while isSavingDraft {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                saveInFlightWaiters.append(continuation)
            }
        }
    }

    /// Test hook (fix round 2): how many callers are currently registered as waiting for the
    /// in-flight `saveDraftNow` write to finish. Not `private`, so a test can poll it to know a
    /// concurrent call has actually reached `waitForNoSaveInFlight` and started waiting, rather than
    /// guessing a sleep duration.
    var pendingSaveWaiters: Int { saveInFlightWaiters.count }

    /// Waiters for the CURRENT account switch (`moveToAccount`) to finish (fix round 2, item 2).
    /// Resumed, and cleared, from `moveToAccount`'s own `defer`, mirroring `saveInFlightWaiters`. Used
    /// by `waitForNoMove`, which the window-close paths (`saveDraftWaitingForMove`,
    /// `discardChangesWaitingForMove`, `finalizeOnClose`) wait on instead of being refused: those
    /// paths are not gated by a disabled button, so a move already in flight when the window closes
    /// must still be allowed to finish before Save or Discard acts, not silently dropped.
    private var moveWaiters: [CheckedContinuation<Void, Never>] = []

    /// Suspends until no account switch is in flight; returns immediately when none is.
    ///
    /// A `while`, not an `if` (fix round 3, item 3): same reasoning as `waitForNoSaveInFlight` --
    /// resuming a continuation only schedules the resumed code, it does not run it immediately, so a
    /// NEW switch could start and set `isMovingAccount` back to `true` in that gap. Re-checking after
    /// every resume means a caller only proceeds once the flag is truly clear.
    private func waitForNoMove() async {
        while isMovingAccount {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                moveWaiters.append(continuation)
            }
        }
    }

    /// Test hook (fix round 2): how many callers are currently registered as waiting for the
    /// in-flight account switch to finish. Not `private`, for the same reason as `pendingSaveWaiters`.
    var pendingMoveWaiters: Int { moveWaiters.count }

    /// Persists the draft after waiting for any account switch already in flight to finish (fix round
    /// 2, item 2). For the window-close paths ONLY (`ComposeCloseGuard`'s save closure and
    /// `finalizeOnClose`): those are not gated by a disabled Save Draft button the way a live click
    /// is, so Escape / the red button / ⌘W already promised to save on the way out and must
    /// actually do so once the move settles, rather than have `saveDraftNow`'s own `isMovingAccount`
    /// guard silently refuse it. A UI button click still goes through the plain `saveDraftNow()`,
    /// which keeps refusing outright while a move is in flight -- the button is disabled for exactly
    /// that state anyway, so this is not the path a live click takes.
    ///
    /// Returns whether Gmail now holds what is on screen (GRE-518 item 2), which is what the close
    /// prompt's Save decides on: it closes the window only on true, so a save that did not land leaves
    /// the text in front of the user with the reason showing, instead of closing over it. It also
    /// waits out an autosave already in flight, which `saveDraftNow` would otherwise refuse as "busy".
    @discardableResult
    public func saveDraftWaitingForMove() async -> Bool {
        await waitForNoMove()
        await waitForNoSaveInFlight()
        // While Gmail's version stands unanswered (GRE-198), Save keeps both: the close prompt's Save
        // closes the window on true, which is what keeping both is for (chain review). Save Draft, which
        // stays open, is `saveDraftByHand`.
        if draftConflict != nil { return await keepConflictedEditsApart() }
        return await saveDraftNow()
    }

    /// Discards this session's edits after waiting for any account switch already in flight to finish
    /// (fix round 2, item 2). Same reasoning as `saveDraftWaitingForMove`; for `ComposeCloseGuard`'s
    /// discard closure only.
    public func discardChangesWaitingForMove() async {
        await waitForNoMove()
        await discardChanges()
    }

    /// Guarded create-once-then-update. Best-effort. draftId is read+set inside the guard on the
    /// @MainActor, so two autosaves cannot both create a draft.
    ///
    /// fix round 3, item 5: refused once `send()` has committed -- otherwise an autosave that starts
    /// DURING a slow `outbox.enqueue` (large attachments, a slow network) can create or update a draft
    /// that `send()` has already stopped waiting for and will never clean up: a live copy of a message
    /// that has, by the time that write lands, already gone out. There is no exception: the write
    /// before a send, Edit Draft's included (GRE-512 Task 6), is `writeOutgoing`, not this.
    ///
    /// Writes the draft in its EDITOR form (no signature: that is added at send time), with the
    /// message's threading headers (`threadingHeaders`), since each write replaces Gmail's whole copy.
    ///
    /// Returns whether Gmail holds what is on screen afterwards (GRE-518 item 2): true when the write
    /// landed or there was nothing to write, false when it was refused or failed. Autosave ignores it;
    /// the close prompt's Save (via `saveDraftWaitingForMove`) closes the window only on true.
    @discardableResult
    public func saveDraftNow() async -> Bool {
        // Committed: the outbox owns the message now, and there is nothing left here to lose.
        guard !isSendCommitted else { return true }
        // `!isMovingAccount` (fix round 1, C1/C2): an account switch already waits for a save that was
        // ALREADY in flight when it started (`waitForNoSaveInFlight`); this is the other half, refusing
        // a NEW save that would otherwise start once the switch is under way -- typing continues during
        // a move, and without this an autosave mid-move could quietly write the edit to the OLD
        // account's (about to be deleted) draft and mark it saved, so the move's own snapshot would
        // never see it as still dirty (I1).
        // Refused, not saved: the waiting variant is what a close uses, and it waits these out first.
        guard !isMovingAccount else { return false }
        // Nothing on screen can differ from Gmail's copy: a read-only draft takes no edits.
        guard !isReadOnlyDraft else { return true }
        guard !isSavingDraft else { return false }
        let pending = liveSnapshot()
        guard differsFromLastWrite(pending) else { return true }
        isSavingDraft = true
        // Captured now (fix round 1, C1). As of this change (final review), `sendingAccountId` cannot
        // change while this write is in flight through any public path: `moveToAccount` waits on
        // `waitForNoSaveInFlight` before it touches `sendingAccountId`, `send()` waits the same way
        // before consuming it, and `discardChanges` (the one place that REVERTS it) now holds this
        // same save slot for its whole body (`beginDraftWrite`), so no save can start inside it. That
        // last part is new: until this change, discard only waited for a save to finish BEFORE it
        // began, and an autosave could start during its delete await and be in flight when discard
        // reverted the account, which made the UPDATE branch's mismatch check below reachable. The
        // CREATE branch's was not, because discard's delete path clears `draftId` only after that
        // same await, so a save starting inside it took the update branch.
        //
        // The capture and both mismatch branches stay as defense-in-depth: if a future change adds a
        // new `sendingAccountId`-mutating call site, or loosens one of these waits, they are what stop
        // a draft from being silently adopted under (or a create orphaned in) the wrong account. No
        // test drives them directly; doing so would first mean breaking one of the invariants above.
        let savingAccountId = sendingAccountId
        defer { endDraftWrite() }
        // C2: an existing draft whose id is still unknown gets one more try, and is NEVER created
        // instead. A create here is a second draft; sending it leaves the original behind.
        if isEditingExistingDraft, draftId == nil {
            draftId = await resolveExistingDraftID()
            guard draftId != nil else { draftSaveError = Self.draftNotFoundMessage; return false }
            draftSaveError = nil
        }
        // A reopened draft whose headers could not be read at open: one more try before this write
        // replaces Gmail's copy (final review, M3), since a failure at open is often transient. Still
        // unreadable, the edit is written anyway, without them (the brief's "proceed with none").
        if isEditingExistingDraft { _ = await rereadUnknownThreadingHeaders() }
        let html = RichTextHTML.html(from: body); let text = RichTextHTML.plainText(from: body)
        // `lastSaved` moves only on SUCCESS. Recording it after a failed write would convince the next
        // save there was nothing to do and lose the edit silently.
        if let id = draftId {
            // Changed in Gmail since this window's last write (GRE-198): not replaced. The banner asks.
            if await gmailChangedDraft(id, accountId: savingAccountId) { return false }
            gmailHoldsReopenedCopy = false
            // Keep Mine writes over Gmail's version, the message `writtenMessageID` now names.
            let overGmailsVersion = rewriteAfterConflict ? writtenMessageID : nil
            do {
                let written = try await composing.updateDraft(id: id, to: draftRecipients(), cc: parse(cc), bcc: parse(bcc), subject: subject, text: text, html: html, attachments: outgoingAttachments, threadId: parentThreadId, from: outgoingFrom, inReplyTo: threadingHeaders.inReplyTo, references: threadingHeaders.references, accountId: savingAccountId)
                guard sendingAccountId == savingAccountId else { return false }
                gmailMayHoldAssembledCopy = false   // the editor form is Gmail's copy again
                writtenMessageID = written.messageId
                rewriteAfterConflict = false
                // Gmail deleted the version this write replaced; so does the local list (live check,
                // 2026-11-04: it stayed listed beside this window's copy until a sync). Best effort:
                // the next sync removes it regardless.
                if let theirs = overGmailsVersion, theirs != written.messageId {
                    try? await composing.dropReplacedDraftCopy(messageID: theirs, draftId: id, accountId: savingAccountId)
                }
                lastSaved = pending
                draftWrites += 1
                draftSaveError = nil
                return true
            } catch {
                // Said, not swallowed (GRE-518 item 2): a bare `catch {}` here let the close prompt's
                // Save report success over an edit Gmail never received.
                draftSaveError = Self.draftChangesSaveFailedMessage
                Self.logWriteFailure("Draft update failed", error)
                return false
            }
        }
        let created: DraftWrite
        do {
            created = try await composing.saveDraft(to: draftRecipients(), cc: parse(cc), bcc: parse(bcc), subject: subject, text: text, html: html, attachments: outgoingAttachments, threadId: parentThreadId, from: outgoingFrom, inReplyTo: threadingHeaders.inReplyTo, references: threadingHeaders.references, accountId: savingAccountId)
        } catch {
            draftSaveError = Self.draftSaveFailedMessage
            Self.logWriteFailure("Draft create failed", error)
            return false
        }
        guard sendingAccountId == savingAccountId else {
            // The account moved out from under this create while it was in flight. Adopting
            // `created` here would pair a draft id made under `savingAccountId` with whatever
            // account is sending now -- exactly the mismatch C1 describes. Delete it instead; it
            // was never wanted under the account sending is about to leave behind.
            await deleteDraftOrRemember(id: created.draftId, accountId: savingAccountId)
            return false
        }
        draftId = created.draftId
        writtenMessageID = created.messageId
        rewriteAfterConflict = false
        lastSaved = pending
        draftWrites += 1
        draftSaveError = nil
        return true
    }

    /// Whether there is anything to write: the one answer for `saveDraftNow` and for quitting
    /// (`hasUnsavedWork`).
    private func differsFromLastWrite(_ pending: Snapshot) -> Bool {
        if draftId == nil && !isEditingExistingDraft {
            // Nothing on the server yet: create only for content somebody actually wrote (GRE-469),
            // and not twice for the same content (`lastSaved`, which is what collapses Save's two
            // writes into one).
            return pending != prefilled && pending != lastSaved
        }
        // A draft already exists (this session's, or the reopened one): write whenever the screen
        // differs from what that draft holds, which is the last successful write or, before any,
        // the prefilled content. NOT `isDirty` (final review, C1): edit a reopened draft, let it
        // autosave, then edit back to the original, and `isDirty` says false while Gmail still
        // holds the autosaved edit -- which Send would then send.
        return rewriteAfterConflict || pending != (lastSaved ?? prefilled)
    }

    /// Releases the save slot `isSavingDraft` holds, and wakes everything waiting on it
    /// (`waitForNoSaveInFlight`). The one exit for `saveDraftNow`, `discardChanges` and
    /// `writeOutgoing`, the three writers that hold the slot.
    private func endDraftWrite() {
        isSavingDraft = false
        let waiters = saveInFlightWaiters
        saveInFlightWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Deletes a draft, and on failure remembers it for `retryPendingDraftDeletes` and says so on
    /// `draftCleanupNotice` (final review, C4). Every draft delete this model makes goes through here:
    /// each one is either a copy of this message in the wrong place or one that is about to be sent,
    /// and a `try?` that forgot a failure left that copy live in Drafts for good.
    private func deleteDraftOrRemember(id: String, accountId: String) async {
        do {
            try await composing.deleteDraft(id: id, accountId: accountId)
        } catch {
            pendingDraftDeletes.append((draftId: id, accountId: accountId))
            draftCleanupNotice = Self.draftCleanupMessage
        }
    }

    /// Tries every remembered delete once more (C4). Called before a send's enqueue, after a
    /// successful send, and when the window closes. What still fails stays on the list, and the notice
    /// stays up; the notice clears when the list is empty.
    private func retryPendingDraftDeletes() async {
        guard !pendingDraftDeletes.isEmpty else { return }
        // Taken off the list for the duration, so a concurrent retry (a close during a send's retry)
        // does not delete the same draft twice; anything added meanwhile is kept.
        let attempt = pendingDraftDeletes
        pendingDraftDeletes = []
        var stillFailing: [(draftId: String, accountId: String)] = []
        for delete in attempt {
            do { try await composing.deleteDraft(id: delete.draftId, accountId: delete.accountId) }
            catch { stillFailing.append(delete) }
        }
        pendingDraftDeletes.append(contentsOf: stillFailing)
        draftCleanupNotice = pendingDraftDeletes.isEmpty ? nil : Self.draftCleanupMessage
    }

    /// Test hook (final review, C4): the deletes still waiting to be retried, as (draft id, account).
    var pendingDraftDeleteIDs: [String] { pendingDraftDeletes.map(\.draftId) }

    /// Throw away this session's edits.
    ///
    /// Autosave is live while editing, so by the time the user chooses Discard their edits may
    /// already be on the server. Reverting therefore means WRITING BACK, not merely closing: for a
    /// reopened draft the snapshot taken at the end of `prefill` is the pre-session content, and that
    /// is what goes back. A draft this session created is deleted instead. A draft that existed
    /// before the window opened is never deleted (founder decision, spec 4.1).
    public func discardChanges() async {
        // A send in flight or handed off already owns this draft (see `isSendCommitted`). For a
        // REOPENED draft that draft is the very one `enqueueExistingDraft` gave the outbox, so
        // writing the pre-session content back here would make the outbox send text the user never
        // meant to send. The guard sits in the model, not only at the call site, so every caller is
        // safe; `ComposeWindow` additionally never raises the dialog once this is true.
        //
        // `!isMovingAccount` (fix round 1, C2): a discard during a move could delete the draft the move
        // is about to adopt, or revert the account out from under it, leaving an orphan behind in
        // whichever account the move's create had already reached. Refuse outright; the move itself
        // will finish (or fail cleanly on its own), and the next Discard attempt after that is safe.
        guard !isMovingAccount, !isSendCommitted else { return }
        // Promoted item 3 (fix round 2): wait for a FIRST autosave create already in flight, even
        // with no account switch involved at all. Without this, Discard could see `draftId` still
        // nil (that create has not returned yet), have nothing to delete, and then have the create
        // land afterward and adopt itself as this compose's draft -- an orphan the user already said
        // to throw away.
        await waitForNoSaveInFlight()
        guard !isMovingAccount, !isSendCommitted else { return }   // re-check: either could have changed while waiting
        autosaveTask?.cancel()
        // Holds the save slot for the whole discard (final review): an autosave waiting on
        // `waitForNoSaveInFlight` must not start inside the write-back or delete below, where it
        // would write the edit being thrown away, possibly under the account this is about to revert.
        // It runs after, sees the reverted content, and finds nothing to write.
        isSavingDraft = true
        defer { endDraftWrite() }
        // Changed in Gmail (GRE-198): Don't Save leaves that version as it is. Writing the content read at
        // open back over it, or deleting a draft this window made, would throw the other edit away too.
        if let id = draftId, await gmailChangedDraft(id, accountId: sendingAccountId) { return }
        if isEditingExistingDraft {
            if let id = draftId, !isReadOnlyDraft {
                do {
                    gmailHoldsReopenedCopy = false
                    // `reopenedOriginal` when `prefill` cut the signature out of the editor: the prefilled
                    // text no longer holds it, and the draft as Gmail held it does.
                    // A draft that opened with photos in its text is written back WITH them (GRE-546),
                    // from the prefilled body itself: its string alone would drop every one.
                    let photos = RichTextHTML.inlineImages(in: prefilledBody)
                    // Gmail's own parts name its photos by their own Content-IDs; when one had to be
                    // renamed on import, they no longer match, so the prefilled body is written instead.
                    let photoBody = !photos.isEmpty && (reopenedOriginal.map { original in
                        photos.contains { !original.html.contains("cid:\($0.contentID)") } } ?? true)
                    let written = try await composing.updateDraft(id: id, to: parse(prefilled.to), cc: parse(prefilled.cc),
                                                    bcc: parse(prefilled.bcc), subject: prefilled.subject,
                                                    text: photoBody ? RichTextHTML.plainText(from: prefilledBody)
                                                        : reopenedOriginal?.text ?? prefilled.body,
                                                    html: photoBody ? RichTextHTML.html(from: prefilledBody)
                                                        : reopenedOriginal.map(\.html).flatMap { $0.isEmpty ? nil : $0 },
                                                    attachments: prefilledAttachments + photos.map(\.asAttachment),
                                                    threadId: parentThreadId,
                                                    from: Self.formatted(prefilled.fromEmail, in: identities),
                                                    inReplyTo: threadingHeaders.inReplyTo,
                                                    references: threadingHeaders.references,
                                                    accountId: sendingAccountId)
                    // Gmail's copy is the pre-session content again, so a later save compares against
                    // that (not the discarded edit) and finds nothing to write. A failed write-back
                    // leaves `lastSaved` alone, so the close path tries it again.
                    // Gmail's copy holds the content read at open again when it was written back from
                    // `reopenedOriginal` (concern 4, condition 3).
                    if reopenedOriginal != nil { gmailHoldsReopenedCopy = true }
                    writtenMessageID = written.messageId
                    rewriteAfterConflict = false
                    lastSaved = prefilled
                } catch {}
            }
        } else if let id = draftId {
            draftId = nil
            lastSaved = nil
            await deleteDraftOrRemember(id: id, accountId: sendingAccountId)
            // A NEW message's draft, deleted under wherever it currently lives -- `sendingAccountId`
            // already reflects that, switched or not, so this is right regardless of the line below.
        }
        // A new message's account switch is an edit too (spec 2.4-2.5's whole point is that choosing
        // another account's address changes what gets sent and where it is filed), so Discard must
        // undo it along with everything else. `Self.account(of: intent)` is the ORIGINAL sending
        // account for a `.new` intent; it is a pure read of the intent itself, so it is always the
        // pre-session answer no matter how many times the picker has since moved `sendingAccountId`.
        // A reopened draft never reaches here (`isEditingExistingDraft` took the branch above) and
        // could not have switched account in the first place, so this is `.new`-only in practice.
        if !isEditingExistingDraft, sendingAccountId != Self.account(of: intent),
           let originalGroup = identityGroups.first(where: { $0.accountId == Self.account(of: intent) }) {
            sendingAccountId = originalGroup.accountId
            identities = originalGroup.identities
            makeAccountLead(originalGroup.accountId)
        }
        // Reset the live fields to the prefilled snapshot so `isDirty` is false when this returns.
        // The confirmation dialog's Discard button calls `dismiss()` right after this, which tears
        // down the sheet and fires `ComposeWindow`'s `.onDisappear { finalizeOnClose() }`. Without
        // this reset, isDirty would still read true there, and finalizeOnClose would immediately
        // re-save (or, for a session-created draft, re-create) the very content Discard just threw
        // away.
        to = prefilled.to
        cc = prefilled.cc
        bcc = prefilled.bcc
        subject = prefilled.subject
        // Re-marked (app/compose-quote-design.md §4): rebuilt from a String, the body lost `.fwQuote`,
        // and with it the quote's HTML wrapper and its look in the editor.
        let restored = NSMutableAttributedString(string: prefilled.body)
        if let q = Self.quoteBoundary(in: prefilled.body) {
            restored.addAttribute(.fwQuote, value: true, range: NSRange(location: q, length: restored.length - q))
        }
        // The prefilled body itself when it holds photos (GRE-546), which its string cannot restore.
        body = prefilledBody.containsAttachments ? prefilledBody : restored
        attachments = prefilledAttachments
        // A cut signature switched off is an edit too (N1), so Discard switches it back on.
        if cutSignatureHTML != nil { includeSignature = true }
        // The address too, or Discard leaves the compose on the alias it was about to abandon and
        // `isDirty` stays true, which is the whole point of this reset.
        if let restored = identities.first(where: { $0.email == prefilled.fromEmail }) {
            selectedIdentity = restored
            signatureHTML = SignatureChoice.usable(restored.signatureHTML)
        } else {
            // I2 (fix round 1): nothing in the (possibly just-reverted) account's OWN identities
            // matches what this compose was prefilled with -- an empty or unreadable sendAs list, most
            // often right after reverting an account switch back to an account whose list came back
            // empty. Falling back to that account's own default (its primary, or nil when it truly has
            // none) rather than leaving whatever the ABANDONED account's identity still was selected,
            // which is what "sendingAccountId reverted to B but A's identity is still showing" means:
            // `identities` and `selectedIdentity` disagreeing about which account they belong to.
            selectedIdentity = SignatureChoice.identity(in: identities)
            signatureHTML = SignatureChoice.signature(in: identities)
        }
    }

    // MARK: A draft changed in Gmail (GRE-198)

    /// Whether draft `id` changed in Gmail since this window's last write; if so the conflict is
    /// recorded and autosave stops. A look that fails counts as unchanged: the write after it fails the
    /// same way when Gmail cannot be reached, and an offline Send must still reach the outbox.
    private func gmailChangedDraft(_ id: String, accountId: String) async -> Bool {
        if draftConflict != nil { return true }
        guard let written = writtenMessageID,
              let current = try? await composing.draftMessageID(id: id, accountId: accountId),
              current != written else { return false }
        draftConflict = DraftConflict(gmailMessageID: current)
        autosaveTask?.cancel()
        return true
    }

    /// Asks Gmail whether the draft changed there, with nothing to write (live check, 2026-11-04): a
    /// write's own look comes only with an edit here, so a draft changed in Gmail web after this
    /// window's last save never asked. Called when the window comes back to the front and by Save Draft.
    /// Quiet when Gmail cannot be asked. A write that starts or lands while the look is out makes its
    /// answer stale (it may predate that write), so the answer is then dropped: the write looked itself.
    public func checkGmailForChanges() async {
        guard draftConflict == nil, !isReadOnlyDraft, !handedOff, !isSavingDraft, !isResolvingConflict,
              !isMovingAccount, !isSendCommitted, sendState != .sending,
              let id = draftId, let written = writtenMessageID else { return }
        let writes = draftWrites, account = sendingAccountId
        guard let current = try? await composing.draftMessageID(id: id, accountId: account) else { return }
        guard draftConflict == nil, !isSavingDraft, draftWrites == writes, draftId == id,
              sendingAccountId == account, writtenMessageID == written, current != written else { return }
        draftConflict = DraftConflict(gmailMessageID: current)
        autosaveTask?.cancel()
    }

    /// Save Draft and ⌘S: the window stays open (founder, 2026-11-04: a saved document does not close).
    /// Writes an edit, or with nothing new asks Gmail anyway, so a version saved there is never passed
    /// over in silence. While the question stands it only keeps asking: keeping both versions is for a
    /// window closing with it unanswered. True when Gmail holds what is on screen.
    @discardableResult
    public func saveDraftByHand() async -> Bool {
        await waitForNoMove()
        await waitForNoSaveInFlight()
        guard draftConflict == nil else { return false }
        let writes = draftWrites
        guard await saveDraftNow() else { return false }
        if draftWrites == writes { await checkGmailForChanges() }
        return draftConflict == nil
    }

    /// Keep Mine: this window's text replaces Gmail's version, written at once, and autosave resumes.
    public func keepMine() async {
        guard let conflict = draftConflict, !isResolvingConflict else { return }
        isResolvingConflict = true
        defer { isResolvingConflict = false }
        // Over the version Gmail holds NOW (chain review): Gmail web keeps saving while the draft is open
        // there, and the one seen at the conflict may already be gone.
        writtenMessageID = await currentGmailMessageID() ?? conflict.gmailMessageID
        draftConflict = nil
        draftConflictError = nil
        rewriteAfterConflict = true
        await saveDraftWaitingForMove()
    }

    /// Gmail's current message for this draft, or nil when it cannot be asked.
    private func currentGmailMessageID() async -> String? {
        guard let id = draftId else { return nil }
        return try? await composing.draftMessageID(id: id, accountId: sendingAccountId)
    }

    /// Keep Mine or Use Gmail's Version is under way: the banner's buttons wait for it.
    public private(set) var isResolvingConflict = false

    /// Use Gmail's Version: this window's edits are dropped and it reopens on Gmail's copy, which is
    /// first brought into the store (the next sync would, but the window should not wait on it).
    public func useGmailVersion() async {
        guard let conflict = draftConflict, let id = draftId, !isResolvingConflict else { return }
        isResolvingConflict = true
        defer { isResolvingConflict = false }
        // The version Gmail holds NOW (chain review): the one seen at the conflict may have been replaced
        // and deleted since, and adopting it would fail on every try.
        let theirs = await currentGmailMessageID() ?? conflict.gmailMessageID
        draftConflict = DraftConflict(gmailMessageID: theirs)
        do {
            try await composing.adoptDraftVersion(draftId: id, messageID: theirs, accountId: sendingAccountId)
        } catch {
            draftConflictError = Self.gmailVersionFailedMessage
            return
        }
        // This model's close is skipped from here, so an older copy it could not delete gets its retry now.
        await retryPendingDraftDeletes()
        handedOff = true
        autosaveTask?.cancel()
        draftWrites += 1   // the list re-reads: the draft's row is Gmail's copy now
        reopenAs = .editDraft(messageID: theirs, accountId: sendingAccountId)
    }

    /// A window closed with the conflict unanswered: Gmail's version stays the draft, and what was
    /// typed here since the last write is saved beside it as a draft of its own, so neither is lost.
    /// Not after Don't Save, which asked for this window's edits to go.
    @discardableResult
    private func keepConflictedEditsApart() async -> Bool {
        let pending = liveSnapshot()
        guard draftConflict != nil, !closeOwnedByDiscard, pending != (lastSaved ?? prefilled) else { return true }
        let html = RichTextHTML.html(from: body); let text = RichTextHTML.plainText(from: body)
        do {
            _ = try await composing.saveDraft(to: draftRecipients(), cc: parse(cc), bcc: parse(bcc), subject: subject,
                                              text: text, html: html, attachments: outgoingAttachments,
                                              threadId: parentThreadId, from: outgoingFrom,
                                              inReplyTo: threadingHeaders.inReplyTo,
                                              references: threadingHeaders.references,
                                              accountId: sendingAccountId)
        } catch {
            draftSaveError = Self.draftChangesSaveFailedMessage
            Self.logWriteFailure("Draft create beside a conflict failed", error)
            return false
        }
        // What is on screen is in Drafts now, beside Gmail's version: a later close does not copy it again.
        lastSaved = pending
        draftWrites += 1
        return true
    }

    /// An attachment-cadence timer is armed and has not fired yet (GRE-535).
    private var attachmentSaveArmed = false

    /// Debounced autosave; the view calls this on edits.
    public func scheduleAutosave() {
        guard !isReadOnlyDraft, draftConflict == nil else { return }
        // GRE-535: `attachments` is exactly what every draft write uploads (a forward's re-attached
        // files and a forward-as-attachment's .eml included), so it is the one thing to ask. Read at
        // each schedule: the first file added re-arms at 30 s, removing the last re-arms at 2 s.
        // Photos inside the text are re-sent with every write too (GRE-546).
        let holdsFiles = !(attachments.isEmpty && !body.containsAttachments)
        // With files it is a CADENCE, not a debounce (review of the 2026-11-03 merge): a keystroke leaves
        // an armed timer alone, so a save comes at most 30 s after the first unsaved edit. Re-armed on
        // every keystroke, it never fired while someone kept typing, and a crash lost the whole session.
        if holdsFiles, attachmentSaveArmed, let armed = autosaveTask, !armed.isCancelled { return }
        autosaveTask?.cancel()
        let delay = holdsFiles ? attachmentAutosaveDelay : autosaveDelay
        scheduledAutosaveDelay = delay
        attachmentSaveArmed = holdsFiles
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if Task.isCancelled { return }
            // Fired: the next edit arms a new one.
            self?.attachmentSaveArmed = false
            // Past the debounce, the save runs to completion (final review, C3). It runs in a task of
            // its own because an unstructured `Task` does not inherit cancellation: the next keystroke
            // cancels THIS task (the debounce), and a cancelled task cancels the network call inside
            // it (`URLSession` honours cancellation). A create Gmail had already accepted came back as
            // a cancellation, `draftId` stayed nil, and the next autosave created a second draft.
            let save = Task { [weak self] in await self?.autosaveNow() }
            await save.value
        }
    }

    /// The save an autosave performs once its debounce is over: waits for a save already in flight
    /// (C3; `saveDraftNow` would otherwise refuse and drop this edit until the next keystroke), then
    /// saves. Every guard in `saveDraftNow` still applies, a committed send and a move included.
    private func autosaveNow() async {
        await waitForNoSaveInFlight()
        await saveDraftNow()
    }

    /// On window close: cancel the pending autosave, then persist what the user actually WROTE.
    ///
    /// The predicate is `isDirty`, not non-emptiness. Emptiness was the wrong question and is what
    /// created drafts nobody wrote (GRE-469): `prefill` seeds a reply with a recipient, a `Re:`
    /// subject and the quoted original, so a reply is never empty and this always saved. A reopened
    /// draft persists its edits and is never deleted; a draft this session created and then edited
    /// back to the prefilled text is deleted, because it is now content nobody wrote.
    public func finalizeOnClose() async {
        // A Don't Save that closed the window first owns the close (founder, 2026-09-30): it runs the
        // discard and THEN this, so the window's own call here must not save edits being thrown away.
        guard !closeOwnedByDiscard, !handedOff else { return }
        await finalize()
    }

    /// Don't Save, called the moment it is chosen and BEFORE the window closes (founder, 2026-09-30:
    /// the window used to wait 1-2 s on Gmail for the revert). Synchronous on purpose: the window's
    /// close fires `finalizeOnClose`, which must already find this set.
    public func beginDiscardOnClose() { closeOwnedByDiscard = true }

    /// What Don't Save then runs with the window gone: the discard, then the close's own finalisation,
    /// in the order the window used to wait for, so a revert that failed is retried exactly as before.
    public func discardThenFinalize() async {
        await discardChangesWaitingForMove()
        await finalize()
    }

    /// Whether the quoted original opens folded (app/compose-quote-design.md §2): a reply, reply-all or
    /// reopened draft does; a forward, whose content is the point of it, does not.
    public var quoteStartsFolded: Bool {
        switch intent {
        case .reply, .replyAll: true
        // A reopened forward draft is a forward (review, 2026-09-30), by the subject test
        // `isReplyDraft` uses.
        // A reopened draft folds only when it is a REPLY (security review, 2026-10-02): a draft started
        // from a link whose body merely ends like a quote must not hide that tail.
        case .editDraft:
            !(replyInReplyTo ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                && !{ let s = subject.trimmingCharacters(in: .whitespaces).lowercased(); return s.hasPrefix("fwd:") || s.hasPrefix("fw:") }()
        default: false
        }
    }

    /// Set by `beginDiscardOnClose`, never cleared: once Don't Save owns the close, it owns it.
    private var closeOwnedByDiscard = false

    private func finalize() async {
        windowClosed = true
        defer { onClosed?() }
        // A send that had ALREADY failed when the window closed (final review, concern 5): the
        // failure may have landed after the window began to close and before this ran, where nobody
        // saw it. Reported through the same path; a repeat of one the user did see is harmless.
        // Reported at the END (round 3), after this close's own save, so "in Drafts" is decided by
        // whether a draft exists THEN: a new message whose send failed before its first autosave is
        // saved right here, and saying otherwise would send the user off to retype it.
        let failedAtClose: String? = {
            // Not the GRE-198 question: once closed, both versions are in Drafts and there is nothing to retry.
            // Nor a message with no recipient: nothing was tried, and the window said what was missing.
            if case .failed(let message) = sendState, message != Self.draftConflictSendMessage,
               message != Self.noRecipientMessage { return message }
            return nil
        }()
        defer { if let failedAtClose { onFailedAfterClose?(failedAtClose, draftId != nil) } }
        // Fix round 2, item 2: wait for an account switch already in flight before deciding anything.
        // This path is not gated by a disabled button -- the window can close via Escape, the red
        // button or ⌘W while a move is still running -- so it must let the move finish and act on
        // whatever it leaves behind, rather than have `saveDraftNow`'s own `isMovingAccount` guard
        // silently refuse the very persist-what-was-written this method promises to do.
        await waitForNoMove()
        autosaveTask?.cancel()
        // C4: whatever delete failed earlier gets one more try on the way out, sent or not. This runs
        // BEFORE the committed-send return below on purpose: after a send, a leftover is a live copy
        // of the message that just went out.
        await retryPendingDraftDeletes()
        // A save already in flight finishes first (final review, C3): `saveDraftNow` refuses while one
        // is running, so without this the edits typed after that save's snapshot were dropped here.
        await waitForNoSaveInFlight()
        // Once a send is in flight or done, `send()` has already handed the message to the durable
        // outbox, and the 280a autosave draft, if there was one, IS the message being sent (GRE-512
        // Task 5). Re-persisting here would write over the message on its way out, or, with no draft,
        // leave an orphan draft in Drafts on EVERY send (GRE-297 live-verify, 2026-08-26). A `.failed` send is NOT skipped:
        // the user's content should still be preserved so they can reopen and retry.
        if isSendCommitted { return }
        if isEditingExistingDraft {
            if !isReadOnlyDraft { await saveDraftNow() }   // persist edits; never delete
            await keepConflictedEditsApart()
            return
        }
        if isDirty {
            await saveDraftNow()
            await keepConflictedEditsApart()
        } else if didCreateDraftThisSession, let id = draftId {
            // Typed, autosaved, then deleted back to the prefilled text. The draft we made is now
            // content nobody wrote, so it goes. Never reached for a pre-existing draft.
            draftId = nil
            lastSaved = nil
            await deleteDraftOrRemember(id: id, accountId: sendingAccountId)
        }
    }

    /// The attribution line's fixed ends. `attribution` writes them and `quoteBoundary` looks for
    /// them, so the line this app emits and the line it recognises cannot drift apart.
    nonisolated static let attributionPrefix = "On "
    nonisolated static let attributionSuffix = " wrote:"

    /// "On <date>, <sender> wrote:", the line above a quoted original.
    static func attribution(sender: String, date: Date?) -> String {
        let when: String
        if let date {
            let df = DateFormatter(); df.dateStyle = .medium; df.timeStyle = .short
            when = "\(df.string(from: date)), "
        } else {
            when = "a previous message, "   // fallback when the parent has no date
        }
        // One line, whatever the sender's display name holds (security review, 2026-10-02): a line break
        // in it split the attribution and reshaped the quote the user sends.
        let oneLine = sender.components(separatedBy: .newlines).joined(separator: " ")
            .filter { !$0.unicodeScalars.allSatisfy(CharacterSet.controlCharacters.contains) }
        return "\(attributionPrefix)\(when)\(oneLine)\(attributionSuffix)"
    }

    /// Where the quoted original starts in a reopened draft's plain text (UTF-16 offset of its
    /// attribution line), or nil when it cannot be found for certain (GRE-512 Task 6 fix 1, I1).
    ///
    /// The FIRST line that reads as an attribution (`attributionPrefix` ... `attributionSuffix`,
    /// trailing whitespace ignored) whose next non-blank line is quoted (starts `>`). That is the block
    /// `quote` appends, and Gmail's own plain replies have the same shape. Unquoted lines further down
    /// are the user's inline answers, inside the quote (option B, app/inline-reply-drafts-options.md;
    /// before it, any such line meant "no quote"). An attribution inside the quote carries a `>` and
    /// cannot match; one followed by the user's own words first is not a quote.
    static func quoteBoundary(in plain: String) -> Int? {
        let text = plain as NSString
        var lines: [(text: String, location: Int)] = []
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byLines) { line, range, _, _ in
            lines.append((line ?? "", range.location))
        }
        for (index, line) in lines.enumerated() {
            let trimmed = String(line.text.reversed().drop(while: \.isWhitespace).reversed())
            guard trimmed.hasPrefix(attributionPrefix), trimmed.hasSuffix(attributionSuffix),
                  trimmed.count > attributionPrefix.count + attributionSuffix.count else { continue }
            // The quote starts at an attribution whose NEXT non-blank line is quoted (option B,
            // app/inline-reply-drafts-options.md): unquoted lines further down are the user's inline
            // answers inside the quote, as in the live editor. Before, ANY unquoted line after it meant
            // "no quote", so a draft answered inline reopened unsigned with raw "> " lines.
            let next = lines[(index + 1)...].map(\.text).first { !$0.allSatisfy(\.isWhitespace) }
            if next?.hasPrefix(">") == true { return line.location }
        }
        return nil
    }

    static func quote(sender: String, date: Date?, plain: String) -> NSAttributedString {
        quote(sender: sender, date: date, text: NSAttributedString(string: plain))
    }

    /// The same quote from text that can hold photos (GRE-550): each line gets its "> " and keeps
    /// whatever it carries, a photo included.
    static func quote(sender: String, date: Date?, text: NSAttributedString) -> NSAttributedString {
        let header = "\n\n\(attribution(sender: sender, date: date))\n"
        // Line breaks normalised FIRST (founder, 2026-09-30): mail ends lines with CRLF, and Swift reads
        // "\r\n" as one Character that is not "\n", so a split on "\n" alone found no lines and only
        // the first of a whole message got its ">".
        let lines = NSMutableAttributedString(attributedString: text)
        for crlf in ["\r\n", "\r"] {
            while case let r = (lines.string as NSString).range(of: crlf), r.location != NSNotFound {
                lines.replaceCharacters(in: r, with: "\n")
            }
        }
        let out = NSMutableAttributedString(string: header)
        let ns = lines.string as NSString
        var start = 0
        while true {
            let next = ns.range(of: "\n", range: NSRange(location: start, length: ns.length - start))
            let end = next.location == NSNotFound ? ns.length : next.location
            out.append(NSAttributedString(string: "> "))
            out.append(lines.attributedSubstring(from: NSRange(location: start, length: end - start)))
            guard next.location != NSNotFound else { break }
            out.append(NSAttributedString(string: "\n"))
            start = end + 1
        }
        // Marked from the attribution line onward (GRE-199), so a signature lands ABOVE the quote and
        // not under the person being quoted. The two leading newlines stay OUTSIDE the mark: they are
        // the gap the user types into, and the caret is placed at 0 (GRE-482).
        let markFrom = 2
        if out.length > markFrom {
            out.addAttribute(.fwQuote, value: true,
                             range: NSRange(location: markFrom, length: out.length - markFrom))
        }
        return out
    }
}

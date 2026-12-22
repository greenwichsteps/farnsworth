import Foundation
import FarnsworthUI
import GmailSync
import GmailAPI
import Compose
import MailStore

struct LiveOutbox: Outboxing {
    let auth: AccountAuth
    let store: MailStore
    /// Where Open Draft's body read saves a draft's embedded images (the same cache `LiveBodyFetch` uses).
    let inlineImageDirectory: URL

    /// A sender for one account. Cheap to build; the token it needs is cached by `AccountAuth`.
    private func sender(for accountId: String) async -> SendOutbox {
        let oauth = await auth.oauth(for: accountId)
        return SendOutbox(api: LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId),
                          store: store, accountId: accountId)
    }

    /// The sender that owns a queued entry, so `retry` and `cancel` act through the credentials
    /// that created it. An outbox id is a UUID we generate, so searching every account is safe — but
    /// SENDING through the wrong account's Gmail is not, which is what one shared sender did.
    ///
    /// A miss is nil, and the caller does nothing (GRE-512). It used to fall back to "the composing
    /// account", which was the migrated one; there is no such account any more, since every compose
    /// names its own, and acting through an arbitrary account's credentials on an entry nobody could
    /// find is exactly the guess this type exists not to make.
    ///
    /// **A miss is not only "no such entry".** Both reads are `try?`, so a transient SQLite failure on
    /// the owning account's queue also lands here with the id existing after all. Retry, Cancel or
    /// Undo then does nothing, and Undo reports "too late"; nothing is sent, deleted or cancelled
    /// through the wrong account. Distinguishing "not found" from "could not look" is still not done.
    private func sender(forEntry id: String) async -> SendOutbox? {
        if case .found(let s) = await lookup(entry: id) { return s }
        return nil
    }

    /// Which account's queue holds a row, telling "not there" from "could not read" (security review
    /// of e85dfd7a): Undo and Cancel must not report a queue they could not read as done.
    private enum EntryLookup { case found(SendOutbox), absent, unreadable }
    private func lookup(entry id: String) async -> EntryLookup {
        guard let accounts = try? await store.accounts() else { return .unreadable }
        var unreadable = false
        for account in accounts {
            // Every row, the ones that wait for the user's OK included: Open Draft and Discard act on those.
            guard let queue = try? await store.outboxListing(accountId: account.id) else { unreadable = true; continue }
            if queue.contains(where: { $0.entry.id == id }) { return .found(await sender(for: account.id)) }
        }
        return unreadable ? .unreadable : .absent
    }

    /// `AddressParser.recipients`, the one owner of "typed field to recipient list" (GRE-512 Task 5):
    /// `ComposeModel`'s pre-send write of an autosaved draft uses it too, so both send paths agree.
    private func parse(_ s: String) -> [String] { AddressParser.recipients(s) }
    func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?,
                 attachments: [ComposeAttachment], inReplyTo: String?, references: [String],
                 threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String {
        // The account the compose names, and only that one (GRE-512): its credentials create the
        // Gmail draft, and its queue holds the entry, so its own flush is the one that sends it.
        try await sender(for: accountId).enqueueContent(
            to: parse(to), cc: parse(cc), bcc: parse(bcc), subject: subject, text: text, html: html,
            attachments: attachments.map { OutgoingAttachment(filename: $0.filename, mimeType: $0.mimeType, data: $0.data, contentID: $0.contentID) },
            inReplyTo: inReplyTo, references: references, threadId: threadId, toSummary: to,
            sendAfter: sendAfter, from: from)
    }
    func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String,
                              sendAfter: Date?, accountId: String) async throws -> String {
        // The account the draft lives in (GRE-512); another account's `drafts.send` would 404 it or,
        // on a colliding draft id, send that account's draft instead.
        try await sender(for: accountId).enqueueExistingDraft(draftId: draftId, threadId: threadId, toSummary: toSummary,
                                              subject: subject, sendAfter: sendAfter)
    }
    /// Every account's queue, each through its own credentials (GRE-205). Unscoped, a message
    /// composed in one mailbox would be SENT from another — which the recipient sees and the sender
    /// does not.
    ///
    /// **The fan-out's failures now cross the seam (GRE-205, task 11)**, the same change `LiveFlush`
    /// got: `Outboxing.flush()` used to have no channel for them. Here the only failure the fan-out can
    /// produce is the account enumeration itself, since `SendOutbox.flush` does not throw -- but that
    /// is exactly the one this exists to stop swallowing: if `store.accounts()` throws, nothing sends
    /// and, before this, nothing said so either.
    func flush() async -> [AccountSyncFailure] {
        let auth = self.auth, store = self.store
        return await AccountFanOut(store: store).each { account in
            let oauth = await auth.oauth(for: account.id)
            await SendOutbox(api: LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: account.id),
                             store: store, accountId: account.id).flush()
        }.map(AccountSyncFailure.init)
    }
    /// Send everything queued regardless of its Undo Send hold: at quit (`TerminationFlush`) and when the
    /// Mac goes to sleep (`MailboxCoordinator.sendHeldBeforeSleep`, founder 2026-12-20).
    func flushIgnoringHolds() async -> [AccountSyncFailure] {
        let auth = self.auth, store = self.store
        return await AccountFanOut(store: store).each { account in
            let oauth = await auth.oauth(for: account.id)
            await SendOutbox(api: LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: account.id),
                             store: store, accountId: account.id).flush(ignoringHolds: true)
        }.map(AccountSyncFailure.init)
    }
    func retry(id: String) async { await sender(forEntry: id)?.retry(id: id) }
    func cancel(id: String) async { await sender(forEntry: id)?.cancel(id: id) }
    func undo(id: String) async -> Bool { await undoOutcome(id: id) == .done }
    func undoOutcome(id: String) async -> OutboxTakeBack {
        switch await lookup(entry: id) {
        case .found(let s): Self.takeBack(await s.undoOutcome(id: id))
        case .absent: await ledgerTakeBack(id)
        case .unreadable: .refused(anotherCopy: false)
        }
    }
    func cancelOutcome(id: String) async -> OutboxTakeBack {
        switch await lookup(entry: id) {
        case .found(let s): Self.takeBack(await s.cancelOutcome(id: id))
        case .absent: await ledgerTakeBack(id)
        case .unreadable: .refused(anotherCopy: false)
        }
    }
    /// No account's table holds the row, but its id may still be live: revoke it, so a copy put back
    /// later is not sent (security review of afab556c). Needs no account's credentials.
    private func ledgerTakeBack(_ id: String) async -> OutboxTakeBack {
        do { return try await store.claimOutboxForUndo(id: id) ? .done : .tooLate }
        catch QueueLedgerError.anotherCopy { return .refused(anotherCopy: true) }
        catch { return .refused(anotherCopy: false) }
    }
    private static func takeBack(_ o: SendOutbox.UndoOutcome) -> OutboxTakeBack {
        switch o {
        case .undone: .done
        case .tooLate: .tooLate
        case .refused(let another): .refused(anotherCopy: another)
        }
    }
    func discard(id: String) async -> Bool { await sender(forEntry: id)?.discard(id: id) ?? false }
    func prepareDraft(id: String) async -> OutboxDraftOpening {
        guard let account = await account(forEntry: id) else { return .gone }
        switch await sender(for: account).prepareToOpenDraft(id: id, inlineImageDirectory: inlineImageDirectory) {
        case .ready(let messageID): return .ready(messageID: messageID, accountId: account)
        case .gone: return .gone
        case .unavailable: return .unavailable
        }
    }
    private func account(forEntry id: String) async -> String? {
        for account in (try? await store.accounts()) ?? [] {
            let queue = (try? await store.outboxListing(accountId: account.id)) ?? []
            if queue.contains(where: { $0.entry.id == id }) { return account.id }
        }
        return nil
    }
    /// A row still inside its Undo Send window is left OUT of the pane, matching `outboxCount`. The
    /// status bar's Undo is its affordance; the pane's Cancel deletes the message, and putting the two
    /// a row apart for the length of every send is a trap (review M7).
    ///
    /// Scoped to `accounts` (GRE-205 fix wave I1), matching `MailStore.outboxCount(accounts:)`: that
    /// scoped count is what decides whether the sidebar's Outbox row -- and so this pane -- shows at
    /// all, so an unscoped `entries()` could disagree with it in the worst direction: scoped to B, a
    /// failed send in A left the badge at zero, the row never drew, and Retry/Cancel for that entry
    /// were unreachable from ANY scope.
    func entries(accounts: Set<String>) async -> [OutboxUIEntry] {
        let now = Date()
        // Only the accounts in scope, filtered from the full account list rather than iterated
        // directly, so an id in `accounts` that no longer exists (a just-removed account, say) is
        // silently skipped rather than a wasted lookup.
        // Re-sorted by `createdAt` across accounts, because each account's queue is ordered only
        // WITHIN itself — concatenating them groups the pane by account, which is not a thing the
        // user asked for and reads as mail queued out of order.
        //
        // A row that waits for the user's OK is listed whatever its hold says (fix round 2026-12-20:
        // fail visible): its hold was written by whoever wrote the row, and no Undo button offers it.
        let known = (try? await store.accounts()) ?? []
        var es: [OutboxListing] = []
        for a in known where accounts.contains(a.id) {
            es += (try? await store.outboxListing(accountId: a.id)) ?? []
        }
        es.sort { $0.entry.createdAt < $1.entry.createdAt }
        return es
            .filter { $0.needsYourOK || ($0.entry.sendAfter.map { now >= $0 } ?? true) }
            .map { OutboxUIEntry(id: $0.entry.id, to: $0.entry.toSummary, subject: $0.entry.subject,
                                 status: $0.displayStatus, error: $0.entry.lastError, needsYourOK: $0.needsYourOK) }
    }
}

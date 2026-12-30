import Foundation

/// View model for the Outbox pane: lists in-flight/queued/failed sends and drives retry/cancel.
/// Thin by design — `Outboxing` (the seam over `SendOutbox`) owns all the actual state; this
/// model just snapshots `entries()` for the view and reloads after any mutating call, mirroring
/// the pattern used by `SidebarModel`/`MailListModel` over `MailStore`.
@MainActor
@Observable
public final class OutboxModel {
    public private(set) var entries: [OutboxUIEntry] = []
    private let outbox: any Outboxing

    public init(outbox: any Outboxing) { self.outbox = outbox }

    /// `accounts` has no default (GRE-205 fix wave I1), matching `Outboxing.entries(accounts:)`: a
    /// default would let this pane silently disagree with the sidebar's scoped Outbox badge again.
    public func load(accounts: Set<String>) async { entries = await outbox.entries(accounts: accounts) }

    /// Called after every action this pane takes (Retry, Cancel, Open Draft, Discard), once its own
    /// list has reloaded: the coordinator reloads the sidebar here, so the Outbox count moves with the
    /// row (live, 2026-12-21: it lagged a Discard by up to 20 s, until the next periodic reload).
    public var onChange: (@MainActor () async -> Void)?

    /// The reload after an action: this pane's list, then whoever else shows the Outbox.
    private func reload(accounts: Set<String>) async {
        await load(accounts: accounts)
        await onChange?()
    }

    public func retry(id: String, accounts: Set<String>) async {
        await outbox.retry(id: id)
        await reload(accounts: accounts)
    }

    public func cancel(id: String, accounts: Set<String>) async {
        // Never a row on its way to Gmail (review 3-compose-send #8); `SendOutbox.cancel` refuses it
        // too, atomically, for a row that started sending after this list was read.
        if let entry = entries.first(where: { $0.id == id }), !Self.canCancel(entry) { return }
        notice = nil
        switch await outbox.cancelOutcome(id: id) {
        case .done: break
        case .tooLate: notice = Self.cancelTooLate
        case .refused(let anotherCopy): notice = anotherCopy ? Self.cancelRefusedAnotherCopy : Self.cancelRefused
        }
        await reload(accounts: accounts)
    }

    /// Rows that wait for the user's OK whose draft Gmail no longer has: they offer only Discard.
    public private(set) var goneDrafts: Set<String> = []
    /// Said under the list when Open Draft could not reach Gmail; cleared by the next try.
    public private(set) var notice: String?

    /// Open Draft on a row that waits for the user's OK (security review of the fix round, 1): the
    /// draft is read from Gmail, `compose` opens it (message id, account), and the row leaves the
    /// Outbox, since sending from compose queues its own row; until sent, the draft stays in Drafts.
    public func openDraft(id: String, accounts: Set<String>, compose: (String, String) -> Void) async {
        notice = nil
        switch await outbox.prepareDraft(id: id) {
        case .ready(let messageID, let accountId):
            // The row leaves first (third review): a row still queued while the user sends the draft
            // from compose would send it twice.
            guard await outbox.discard(id: id) else {
                notice = Self.discardNotFinal
                await reload(accounts: accounts)
                return
            }
            compose(messageID, accountId)
            await reload(accounts: accounts)
        case .gone:
            goneDrafts.insert(id)
        case .unavailable:
            notice = Self.draftUnavailable
        }
    }

    /// Discard on a row that waits for the user's OK: the row goes, the Gmail draft stays in Drafts.
    /// A discard the store refused (it could not make it final) is said under the list, not left to
    /// look done.
    public func discard(id: String, accounts: Set<String>) async {
        notice = nil
        if await outbox.discard(id: id) {
            goneDrafts.remove(id)
        } else {
            notice = Self.discardNotFinal
        }
        await reload(accounts: accounts)
    }

    /// The state of a row that failed the queue's check (fix round 2026-12-20: fail visible).
    public static let needsYourOK = "Needs your OK"
    public static let needsYourOKExplanation = "Farnsworth could not confirm that it queued this message. Open the draft to check it before you send it."
    public static let draftGoneExplanation = "This draft is no longer in Gmail."
    public static let draftUnavailable = "Couldn't reach Gmail to open the draft. Try again."
    public static let discardConfirmationTitle = "Discard this message from the Outbox?"
    public static let discardConfirmationMessage = "It isn't sent. The draft stays in Drafts."
    /// Security review 2026-12-21, 2: a Discard the keychain could not record.
    public static let cancelRefusedAnotherCopy = "Not canceled. Another copy of Farnsworth is open and may still send it. Quit both, then open one."
    public static let cancelTooLate = "Too late to cancel. The message was sent or is being sent."
    public static let cancelRefused = "Farnsworth couldn't cancel this right now. It's still in the Outbox. Try again."
    public static let discardNotFinal = "Farnsworth couldn't remove this from the Outbox safely right now. It isn't sent. Try again later."

    /// Whether a row offers Cancel: not while it is being sent (review 3-compose-send #8), when Gmail
    /// may already be delivering it.
    public static func canCancel(_ entry: OutboxUIEntry) -> Bool { entry.status != "sending" }

    /// Cancel deletes the message from Gmail for good (`drafts.delete`), so it asks first (founder's
    /// rule: a permanent deletion needs a confirmation; review 3-compose-send #8).
    public static let cancelConfirmationTitle = "Cancel sending and delete this message?"
    public static let cancelConfirmationMessage = "The message is deleted permanently, not moved to Trash."
}

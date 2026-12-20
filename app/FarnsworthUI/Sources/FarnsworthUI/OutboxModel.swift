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

    public func retry(id: String, accounts: Set<String>) async {
        await outbox.retry(id: id)
        await load(accounts: accounts)
    }

    public func cancel(id: String, accounts: Set<String>) async {
        // Never a row on its way to Gmail (review 3-compose-send #8); `SendOutbox.cancel` refuses it
        // too, atomically, for a row that started sending after this list was read.
        if let entry = entries.first(where: { $0.id == id }), !Self.canCancel(entry) { return }
        await outbox.cancel(id: id)
        await load(accounts: accounts)
    }

    /// Whether a row offers Cancel: not while it is being sent (review 3-compose-send #8), when Gmail
    /// may already be delivering it.
    public static func canCancel(_ entry: OutboxUIEntry) -> Bool { entry.status != "sending" }

    /// Cancel deletes the message from Gmail for good (`drafts.delete`), so it asks first (founder's
    /// rule: a permanent deletion needs a confirmation; review 3-compose-send #8).
    public static let cancelConfirmationTitle = "Cancel sending and delete this message?"
    public static let cancelConfirmationMessage = "The message is deleted permanently, not moved to Trash."
}

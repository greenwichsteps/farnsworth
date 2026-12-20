import Foundation
import MailStore

/// Settings > Vacation: load Gmail's auto-responder, edit it, put it back (GRE-207 / GRE-184).
///
/// The shape is load-then-edit-then-write-the-whole-thing, and that is forced rather than chosen:
/// `updateVacation` is a full PUT, so there is no such thing as writing one field. Everything below
/// exists to make sure a save can only ever happen from a responder Gmail actually gave us, and only
/// back to the ACCOUNT that gave it (founder, 2026-09-29: Gmail keeps one responder per mailbox).
@MainActor
@Observable
public final class VacationModel {
    public enum Phase: Equatable {
        case loading
        /// Ready CARRIES what Gmail returned, rather than sitting beside it.
        ///
        /// That is the point: the save payload is built from this baseline and never from a fresh
        /// value, so "the form is ready" and "there is something to merge the form into" must not be
        /// able to come apart. Stored as a separate optional they could, and the guard against it
        /// would be a guard no test could ever fail.
        ///
        /// It carries the ACCOUNT for the same reason. A save writes the whole responder, so the
        /// account it goes to must be the one this baseline was read from, never wherever the picker
        /// points by the time the write runs.
        case ready(VacationAutoReply, accountId: String)
        /// Gmail would not say what the responder is, so there is nothing safe to write back.
        case failed(String)
    }

    public private(set) var phase: Phase = .loading
    /// What Gmail returned, untouched.
    var loaded: VacationAutoReply? {
        guard case .ready(let reply, _) = phase else { return nil }
        return reply
    }
    /// The account the pane shows and the picker names. Nil until `adopt(accounts:)` has been told
    /// who is signed in; nothing loads before then.
    public private(set) var accountId: String?
    /// Every account signed in, for the picker. Empty until `adopt(accounts:)`.
    public private(set) var accounts: [Account] = []
    /// Bumped by every load, so a read that is overtaken (the picker moved on while Gmail was still
    /// answering for the previous account) is dropped rather than shown under the new account's name.
    private var generation = 0
    /// What the form edits.
    public var draft = VacationAutoReply()
    public private(set) var isSaving = false
    public private(set) var saveError: String?
    /// Set when a save lands, cleared the moment the form is edited again, so the confirmation cannot
    /// outlive the state it is confirming.
    public private(set) var didSave = false

    public init(accountId: String? = nil) {
        self.accountId = accountId
    }

    /// Who is signed in, from the store. Keeps the current account while it is still signed in, and
    /// otherwise falls to the first one, with the form reset so the next `loadIfNeeded` reads it.
    public func adopt(accounts: [Account]) {
        self.accounts = accounts
        if let accountId, accounts.contains(where: { $0.id == accountId }) { return }
        reset(to: accounts.first?.id)
    }

    /// Whether the picker may move. Never mid-save: the write must land on the account it started on,
    /// and its answer must not become the baseline of another.
    public var canSwitchAccounts: Bool { !isSaving }

    /// The picker's action. It DISCARDS unsaved edits, so the pane asks first (`hasUnsavedChanges`)
    /// and only calls this once the user has chosen Save or Don't Save.
    public func selectAccount(_ id: String, from responder: any VacationResponding) async {
        guard canSwitchAccounts, id != accountId else { return }
        reset(to: id)
        await load(from: responder)
    }

    private func reset(to id: String?) {
        accountId = id
        generation += 1
        phase = .loading
        draft = VacationAutoReply()
        saveError = nil
        didSave = false
    }

    /// Nothing to save until Gmail has answered AND the user has changed something. Both halves
    /// matter: the second stops a no-op PUT, and the first is what stops a PUT of a default-
    /// constructed responder over a real one while the network is slow.
    public var canSave: Bool {
        guard case .ready(let loaded, _) = phase, !isSaving else { return false }
        return draft != loaded && VacationRules.blocker(draft) == nil
    }

    /// Why the Save button is off, when it is off for a reason worth saying. Nil while there is simply
    /// nothing to save, because "make a change first" is not news.
    public var blocker: String? {
        guard case .ready = phase else { return nil }
        return VacationRules.blocker(draft)
    }

    /// Whether the message box can be edited, or the responder is HTML we would destroy.
    public var canEditMessage: Bool {
        loaded.map(VacationRules.canEditMessage) ?? false
    }

    /// Load unless we already hold a responder from Gmail.
    ///
    /// The pane's `.task` runs every time the Settings tab is shown, and a plain `load` there would
    /// refetch OVER the user's unsaved edits each time they came back to it — silently, since the
    /// server's answer simply replaces the draft. A failed load has no baseline, so this still retries
    /// one of those.
    public func loadIfNeeded(from responder: any VacationResponding) async {
        guard loaded == nil else { return }
        await load(from: responder)
    }

    /// True when the form holds changes Gmail does not have yet.
    ///
    /// Not the same as `canSave`, which is also false while a blocker applies: a draft that is dirty
    /// AND blocked still has unsaved work in it, and saying otherwise would be the lie that loses it.
    public var hasUnsavedChanges: Bool {
        guard case .ready(let loaded, _) = phase else { return false }
        return draft != loaded
    }

    public func load(from responder: any VacationResponding) async {
        guard let accountId else { return }
        generation += 1
        let mine = generation
        phase = .loading
        saveError = nil
        didSave = false
        do {
            let reply = try await responder.get(accountId: accountId)
            guard mine == generation else { return }
            draft = reply
            phase = .ready(reply, accountId: accountId)
        } catch {
            guard mine == generation else { return }
            // No baseline survives a failed read, which is exactly when a write is most dangerous:
            // there would be nothing to merge the form into.
            phase = .failed(error.localizedDescription)
        }
    }

    public func save(to responder: any VacationResponding) async {
        guard canSave, case .ready(let loaded, let account) = phase else { return }
        isSaving = true
        saveError = nil
        didSave = false
        defer { isSaving = false }
        do {
            // The server's own answer becomes the new baseline, so the next save merges against what
            // Gmail holds rather than against what we hoped it would hold.
            let saved = try await responder.update(VacationRules.payload(draft: draft, loaded: loaded),
                                                   accountId: account)
            phase = .ready(saved, accountId: account)
            draft = saved
            didSave = true
        } catch {
            saveError = error.localizedDescription
        }
    }

    /// What the line beside Save Changes says.
    public enum FooterNote: Equatable { case blocked(String), failed(String), unsaved, saved }

    /// A failed save comes before "Unsaved changes": both are true then, and only the first is news.
    public var footerNote: FooterNote? {
        if let blocker { return .blocked(blocker) }
        if let saveError { return .failed(saveError) }
        if hasUnsavedChanges { return .unsaved }
        return didSave ? .saved : nil
    }

    /// Called by the form on any edit, so a "Saved" confirmation cannot sit over unsaved changes.
    public func edited() { didSave = false }
}

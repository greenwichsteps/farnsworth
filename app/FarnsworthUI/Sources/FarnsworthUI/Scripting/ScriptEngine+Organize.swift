import FarnsworthScripting
import Foundation
import MailStore

/// The level-2 organize commands (GRE-655): label, unlabel, mark read or unread, star, unstar, archive
/// and move to Inbox, on ONE message.
///
/// Every change goes through the live `MailboxCoordinator`'s public actions, exactly as the window's
/// menus do, never through the store: that is what queues the change for Gmail, refreshes the list and
/// the sidebar, and offers Undo. The engine then re-reads the message's labels in the store and reports
/// success only when they show what was asked for, since a coordinator action reports a refusal on the
/// status line rather than to its caller. Success means Farnsworth made the change and queued it;
/// Gmail receives it at the next flush.
extension ScriptEngine {
    /// One organize command, as the engine checks it: what to ask the coordinator, and what the
    /// message's labels must hold afterwards.
    enum Organize {
        case label(String), unlabel(String), read(Bool), star(Bool), archive, moveToInbox
    }

    func organize(_ ref: MessageID, _ action: Organize) async throws -> ScriptResult {
        let coordinator = try await readyMailbox()
        let (account, message) = try await resolver.message(ref)
        let target = MailTarget.message(account: account.id, id: message.id)

        let check: (Set<String>) -> Bool
        switch action {
        case .label(let name):
            let label = try await userLabel(named: name, in: account)
            guard await coordinator.applyLabel([target], label: label) else { throw Self.notMade }
            check = { $0.contains(label.labelID) }
        case .unlabel(let name):
            let label = try await userLabel(named: name, in: account)
            await coordinator.removeLabel(target, labelID: label.labelID, account: account.id)
            check = { !$0.contains(label.labelID) }
        case .read(let read):
            await coordinator.markRead([target], read: read)
            check = { $0.contains("UNREAD") != read }
        case .star(let on):
            await coordinator.setStarred([target], on)
            check = { $0.contains("STARRED") == on }
        case .archive:
            await coordinator.archive([target])
            check = { !$0.contains("INBOX") }
        case .moveToInbox:
            await coordinator.moveToInbox([target])
            check = { $0.contains("INBOX") && !$0.contains("SPAM") && !$0.contains("TRASH") }
        }

        let now = try await seams.store.labelIDs(forMessage: message.id, accountId: account.id)
        guard check(now) else { throw Self.notMade }
        return .ok(nil)
    }

    /// The coordinator refused or did not apply the change. Not "Gmail refused": the re-read sees only
    /// the coordinator's local write, and Gmail is asked later, when the queued change is flushed.
    static let notMade = ScriptError(code: .failed, message: "Farnsworth could not make the change.")

    /// The account's own user label with this name, ignoring case. A label id names a different label in
    /// each account, so the lookup never leaves `account`. System labels have commands of their own
    /// (`archive`, `star`, `mark-read`), so they are not matched here.
    func userLabel(named name: String, in account: Account) async throws -> UserLabel {
        guard let label = try await findUserLabel(named: name, in: account) else {
            let wanted = name.trimmingCharacters(in: .whitespaces)
            throw ScriptError(code: .notFound,
                              message: "No label named \(wanted) in \(ScriptTargetResolver.address(account)).")
        }
        return label
    }

    /// `userLabel(named:in:)` without the error, for a caller looking across several accounts.
    func findUserLabel(named name: String, in account: Account) async throws -> UserLabel? {
        let wanted = name.trimmingCharacters(in: .whitespaces)
        let labels = try await seams.store.allLabels(accounts: [account.id])
        return labels.first {
            $0.type == "user" && $0.accountId == account.id && $0.name.caseInsensitiveCompare(wanted) == .orderedSame
        }.map { UserLabel(account: account.id, labelID: $0.id, name: $0.name) }
    }
}

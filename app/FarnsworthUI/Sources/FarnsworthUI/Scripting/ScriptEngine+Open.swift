import FarnsworthScripting
import Foundation
import MailStore

/// The commands that open something in the mailbox window or a compose window (GRE-655 level 1:
/// `open`, `draft`, `reply` without `--send`, `check`), and `save-draft` (level 2), which writes a
/// draft to Gmail without opening anything.
///
/// Level 1 needs no switch because it only shows the user something: these commands return `.ok(nil)`
/// and print no mail. A compose window opened here sends nothing until the user presses Send.
extension ScriptEngine {
    func open(_ target: OpenTarget) async throws -> ScriptResult {
        let coordinator = try await readyMailbox()
        switch target {
        case .inbox(let address):
            if let address {
                let account = try await resolver.single(address)
                await coordinator.setScope(.account(account.id))
            }
            await coordinator.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        case .label(let name, let address):
            try await openLabel(name, address: address, in: coordinator)
        case .search(let query):
            coordinator.updateSearchQuery(query)
            await coordinator.submitSearch(query)
        case .message(let ref):
            let (account, message) = try await resolver.message(ref)
            await coordinator.openFromNotification(messageID: message.id, accountId: account.id)
        }
        return .ok(nil)
    }

    /// The label's sidebar row, in the named account or in whichever single account has a user label
    /// by that name. The same name in two accounts is two rows, so with no account named it is an
    /// error rather than a guess. An account the sidebar is not showing is brought into scope first,
    /// the way opening from a notification does.
    private func openLabel(_ name: String, address: String?, in coordinator: MailboxCoordinator) async throws {
        let accounts = try await resolver.scope(address)
        var hits: [UserLabel] = []
        for account in accounts {
            if let label = try await findUserLabel(named: name, in: account) { hits.append(label) }
        }
        let wanted = name.trimmingCharacters(in: .whitespaces)
        guard let label = hits.first else {
            throw ScriptError(code: .notFound, message: "No label named \(wanted).")
        }
        guard hits.count == 1 else {
            let names = accounts.filter { a in hits.contains { $0.account == a.id } }
                .map(ScriptTargetResolver.address).joined(separator: ", ")
            throw ScriptError(code: .ambiguous,
                              message: "The label \(wanted) is in more than one account (\(names)). Name one with --account.")
        }
        if address != nil {
            await coordinator.setScope(.account(label.account))
        } else if !coordinator.scopedAccounts.contains(label.account) {
            await coordinator.setScope(.all)
            if !coordinator.scopedAccounts.contains(label.account) {
                await coordinator.setScope(.account(label.account))
            }
        }
        // The sidebar's own row, so a name shared with another visible account keeps its suffix.
        let row = coordinator.sidebar.userLabels.first { $0.account == label.account && $0.labelID == label.labelID }
        await coordinator.select(item: .userLabel(row ?? label))
    }

    func check(account: String?) async throws -> ScriptResult {
        let coordinator = try await readyMailbox()
        // An unknown address is an error even though a sync covers every account: a script that names
        // one expects to be told when it is not signed in.
        _ = try await resolver.scope(account)
        await coordinator.syncNow(reconcilingLabels: false)
        return .ok(nil)
    }

    func draft(_ compose: Compose) async throws -> ScriptResult {
        let coordinator = try await readyMailbox()
        let accountId: String
        if let address = compose.account {
            accountId = try await resolver.single(address).id
        } else if let fallback = coordinator.newMessageDefaultAccount {
            accountId = fallback
        } else {
            throw ScriptEngine.noAccount
        }
        coordinator.compose(.new(to: Self.joined(compose.to), accountId: accountId,
                                 seed: ComposeSeed(cc: Self.joined(compose.cc), bcc: Self.joined(compose.bcc),
                                                   subject: compose.subject, body: compose.body)))
        return .ok(nil)
    }

    /// A reply opened for the user to finish. `body` is not used: the compose window builds its own
    /// quoted reply, and only `reply --send` (level 3) sends a body a script wrote.
    func openReply(_ ref: MessageID, all: Bool) async throws -> ScriptResult {
        let coordinator = try await readyMailbox()
        let (account, message) = try await resolver.message(ref)
        coordinator.compose(all ? .replyAll(parentID: message.id, accountId: account.id)
                                : .reply(parentID: message.id, accountId: account.id))
        return .ok(nil)
    }

    /// A new draft in Gmail, plain text, from the account's default address. Nothing opens; the draft
    /// shows in Drafts. Needs one account: the named one, or the only one.
    /// Recipients and subject are checked as `send` checks them, so a draft saved here and sent with
    /// `send-draft` carries no header line and no address nobody typed. A draft may have no recipients.
    func saveDraft(_ compose: Compose) async throws -> ScriptResult {
        try Self.refuseLineBreaks(compose.to + compose.cc + compose.bcc + [compose.subject])
        let to = try Self.recipients(compose.to)
        let cc = try Self.recipients(compose.cc)
        let bcc = try Self.recipients(compose.bcc)
        let account = try await resolver.single(compose.account)
        let written = try await seams.compose.saveDraft(
            to: to, cc: cc, bcc: bcc, subject: compose.subject,
            text: compose.body, html: nil, attachments: [], threadId: nil, from: nil,
            inReplyTo: nil, references: [], accountId: account.id)
        // The draft's message id when Gmail gave one: the id `send-draft`, `read` and `list` use, and
        // the message is in the store at once (`Composer.placeLocally`). `send-draft` also accepts the
        // Gmail draft id, the fallback here.
        return .queued(id: written.messageId ?? written.draftId, sendsAt: nil)
    }

    /// Recipients as one To or Cc line, the way the compose window's fields hold them.
    static func joined(_ addresses: [String]) -> String { addresses.joined(separator: ", ") }
}

import FarnsworthScripting
import Foundation
import MailStore

/// The level-3 commands (GRE-655): `send`, `reply --send` and `send-draft`.
///
/// A scripted send is a send from the window in every way that matters: it goes into the durable
/// outbox, the coordinator's own, so the enqueue, Undo Send and the flush at the end of the hold are
/// one object by construction (it shows in Outbox and survives a quit). It is held for Settings >
/// Undo Send's delay, and the coordinator's `afterSend` then puts up "Message sent." with Undo Send for
/// exactly that hold, as it does for the compose window; with no hold the line shows on its own.
/// The engine passes `from: nil`, which the outbox reads as the sending account's own address;
/// nothing here picks an alias.
///
/// Nothing in this file logs. `run` writes the one `scripting` line (command, level, outcome code,
/// count), so no recipient, subject, body or account id can reach the log from here.
extension ScriptEngine {
    /// A new plain-text message. The account is the named one or the only one: with several and none
    /// named it is a usage error, never `newMessageDefaultAccount`, because a message sent from a
    /// guessed mailbox cannot be taken back once the hold is over.
    func send(_ compose: Compose) async throws -> ScriptResult {
        try Self.refuseLineBreaks(compose.to + compose.cc + compose.bcc + [compose.subject])
        let to = try Self.recipients(compose.to)
        let cc = try Self.recipients(compose.cc)
        let bcc = try Self.recipients(compose.bcc)
        guard !to.isEmpty else {
            throw ScriptError(code: .usage, message: "send needs at least one --to address.")
        }
        try Self.refuseOverCap(to.count + cc.count + bcc.count)
        let coordinator = try await readyMailbox()
        let account = try await resolver.single(compose.account)
        let outbox = coordinator.outbox
        return try await queue(in: coordinator, to: Self.joined(to), subject: compose.subject) { hold in
            try await outbox.enqueue(to: Self.joined(to), cc: Self.joined(cc), bcc: Self.joined(bcc),
                                     subject: compose.subject, text: compose.body, html: nil, attachments: [],
                                     inReplyTo: nil, references: [], threadId: nil, sendAfter: hold,
                                     from: nil, accountId: account.id)
        }
    }

    /// A reply with the script's own text, in the parent's thread with its threading headers, from the
    /// account that holds the parent. Recipients and subject come from the parent's headers through
    /// `replyContext`, the same call the compose window makes. `body` nil means no `--body` was given:
    /// an empty reply is sent only when the caller says so with an empty `--body`.
    func sendReply(_ ref: MessageID, all: Bool, body: String?) async throws -> ScriptResult {
        guard let body else {
            throw ScriptError(code: .usage, message: "reply --send needs --body (it may be empty).")
        }
        let coordinator = try await readyMailbox()
        let (account, message) = try await resolver.message(ref)
        // The sending account's own address and its aliases, which reply-all drops, as compose does.
        // From the engine's own seam (the coordinator's is set only once the window's `.task` runs).
        // Reply-all without them could write to the user's own aliases, so it stops; a plain reply goes
        // to the sender alone and does without them.
        let aliases: [SendAsIdentity]
        do {
            aliases = try await seams.sendAs.addresses(accountId: account.id)
        } catch {
            guard !all else {
                throw ScriptError(code: .failed,
                                  message: "Farnsworth could not read this account's addresses. Nothing was sent.")
            }
            aliases = []
        }
        let mine = Set(([account.email ?? ""] + aliases.map(\.email)).filter { !$0.isEmpty })
        let context: ReplyContext
        do {
            context = try await seams.compose.replyContext(parentID: message.id, all: all, selfAddresses: mine,
                                                           accountId: account.id)
        } catch {
            throw ScriptError(code: .failed, message: "Farnsworth could not read the message to reply to. Nothing was sent.")
        }
        guard !context.to.trimmingCharacters(in: .whitespaces).isEmpty
                || !context.cc.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ScriptError(code: .failed, message: "The message has no one to reply to. Nothing was sent.")
        }
        try Self.refuseOverCap(Self.addressCount([context.to, context.cc]))
        let outbox = coordinator.outbox
        return try await queue(in: coordinator, to: context.to, subject: context.subject) { hold in
            try await outbox.enqueue(to: context.to, cc: context.cc, bcc: "", subject: context.subject,
                                     text: body, html: nil, attachments: [], inReplyTo: context.inReplyTo,
                                     references: context.references, threadId: context.threadId ?? message.threadId,
                                     sendAfter: hold, from: nil, accountId: account.id)
        }
    }

    /// A draft already in Gmail, sent as Gmail holds it (`drafts.send`), from the account it lives in.
    /// `ref.id` is the draft's message id, as `save-draft`, `list` and `read` show it, or failing that
    /// a Gmail draft id the store knows.
    func sendDraft(_ ref: MessageID) async throws -> ScriptResult {
        let coordinator = try await readyMailbox()
        let (account, message, knownDraftID) = try await draftTarget(ref)
        let notDraft = ScriptError(code: .notFound, message: "No draft with id \(ref.id).")
        let labels = try await seams.store.labelIDs(forMessage: message.id, accountId: account.id)
        guard labels.contains("DRAFT") else { throw notDraft }
        let resolved: String?
        if let knownDraftID {
            resolved = knownDraftID
        } else {
            do {
                resolved = try await seams.compose.resolveDraftID(messageID: message.id, accountId: account.id)
            } catch {
                throw ScriptError(code: .failed, message: "Farnsworth could not look up the draft. Nothing was sent.")
            }
        }
        guard let draftId = resolved else { throw notDraft }
        let to = message.toRecipients ?? ""
        guard [to, message.cc ?? "", message.bcc ?? ""].contains(where: { !AddressParser.parse($0).isEmpty }) else {
            throw ScriptError(code: .usage, message: "The draft has no recipients. Nothing was sent.")
        }
        try Self.refuseOverCap(Self.addressCount([to, message.cc ?? "", message.bcc ?? ""]))
        let outbox = coordinator.outbox
        return try await queue(in: coordinator, to: to, subject: message.subject ?? "") { hold in
            try await outbox.enqueueExistingDraft(draftId: draftId, threadId: message.threadId, toSummary: to,
                                                  subject: message.subject ?? "", sendAfter: hold,
                                                  accountId: account.id)
        }
    }

    /// The draft `ref` names: a message id first (the resolver's rules), else a Gmail draft id from the
    /// store's draft rows, looked up only in the accounts `ref` allows, so a draft id is never matched in
    /// an account the caller did not name. The same id in two accounts is ambiguous.
    private func draftTarget(_ ref: MessageID) async throws -> (Account, Message, String?) {
        do {
            let (account, message) = try await resolver.message(ref)
            return (account, message, nil)
        } catch let error as ScriptError where error.code == .notFound {
            var hits: [(Account, Message, String?)] = []
            for account in try await resolver.scope(ref.account) {
                guard let draft = try await seams.store.draft(id: ref.id, accountId: account.id),
                      let messageID = draft.messageId,
                      let message = try await seams.store.message(id: messageID, accountId: account.id) else { continue }
                hits.append((account, message, draft.id))
            }
            guard let hit = hits.first else { throw error }
            guard hits.count == 1 else {
                throw ScriptError(code: .ambiguous,
                                  message: "The id \(ref.id) is in more than one account. Name one with --account.")
            }
            return hit
        }
    }

    /// The tail every send shares, as compose and unsubscribe do it: hold for the Undo Send delay,
    /// queue, then `afterSend` (Undo Send offer and a sync). A failed enqueue queued nothing, so there is
    /// nothing to offer Undo for and `afterSend` is not called. Its error is not passed on: an outbox
    /// error can carry an address. `to` and `subject` name the message in Undo Send's menu when
    /// several sends are held at once; they are shown, never logged.
    private func queue(in coordinator: MailboxCoordinator, to: String, subject: String,
                       _ enqueue: (Date?) async throws -> String) async throws -> ScriptResult {
        let seconds = max(coordinator.undoSendSeconds, 0)
        let hold = seconds > 0 ? Date().addingTimeInterval(seconds) : nil
        let entry: String
        do {
            entry = try await enqueue(hold)
        } catch {
            throw ScriptError(code: .failed, message: "Farnsworth could not queue the message. Nothing was sent.")
        }
        // With a hold, `afterSend` says "Message sent." beside Undo Send. With none it says nothing,
        // which suits the compose window (the user just pressed Send) but would leave a scripted send
        // invisible, so the line is shown here, first, as unsubscribe does: `afterSend` syncs.
        if seconds <= 0 { coordinator.showStatus(MailboxCoordinator.sentLine, duration: .seconds(4)) }
        await coordinator.afterSend(MailboxCoordinator.SendOutcome(archiveThreadID: nil, archiveAccountID: nil,
                                                                   entryID: entry, holdSeconds: seconds,
                                                                   to: to, subject: subject))
        return .queued(id: entry, sendsAt: hold?.formatted(.iso8601))
    }

    /// At most this many To, Cc and Bcc addresses together (controller ruling): limits what a looping or
    /// tricked agent can send in one command. A larger mailing goes through the compose window.
    /// Applies to every scripted send (`send`, `reply --send`, `send-draft`), so a draft or a reply-all
    /// cannot carry more than `send` may. Not to `save-draft`, which sends nothing.
    static let maxRecipients = 100

    static func refuseOverCap(_ count: Int) throws {
        guard count <= maxRecipients else {
            throw ScriptError(code: .usage, message: "A scripted message can have at most 100 recipients.")
        }
    }

    /// Addresses in header values, as `AddressParser` splits them for sending.
    static func addressCount(_ headers: [String]) -> Int {
        headers.reduce(0) { $0 + AddressParser.parse($1).count }
    }

    /// A CR or LF in a header field would start a new header line (`Bcc:` an address the user never
    /// saw). `MIMEBuilder` strips them as well, but stripping turns the value into something nobody
    /// typed, so a script's is refused instead.
    static func refuseLineBreaks(_ fields: [String]) throws {
        guard fields.allSatisfy({ $0.rangeOfCharacter(from: .newlines) == nil }) else {
            throw ScriptError(code: .usage, message: "Recipients and subject cannot contain line breaks.")
        }
    }

    /// Every address in the given fields, one per element of the result, canonically formatted.
    /// A field may hold several, split by `AddressParser`, the parser that turns the compose window's
    /// fields into the recipients that go out (`LiveOutbox.enqueue`); each must then be a plain
    /// `name@domain` address, or the whole command is refused and nothing is queued.
    static func recipients(_ fields: [String]) throws -> [String] {
        var out: [String] = []
        for field in fields {
            for address in AddressParser.parse(field) {
                guard isAddress(address.email) else {
                    throw ScriptError(code: .usage,
                                      message: "Each recipient must be an email address, such as name@example.com.")
                }
                out.append(AddressParser.format([address]))
            }
        }
        return out
    }

    /// One `@`, something before it, and a dotted domain after it, with no spaces or controls.
    static func isAddress(_ s: String) -> Bool {
        let parts = s.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, let local = parts.first, let domain = parts.last,
              !local.isEmpty, domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix("."),
              !domain.contains("..") else { return false }
        let banned = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "<>,;:\"()[]\\"))
        return s.rangeOfCharacter(from: banned) == nil
    }
}

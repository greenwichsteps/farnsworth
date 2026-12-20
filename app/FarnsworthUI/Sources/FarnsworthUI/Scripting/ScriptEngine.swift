import FarnsworthScripting
import Foundation
import MailStore
import os

/// Runs one scripting request (GRE-655) for every front door: the CLI's Apple event, AppleScript and
/// Shortcuts all end here, so the permission check below is the only one there is.
///
/// Order, and why: (1) the permission switch for the request's level, read from the keychain on every
/// call, BEFORE anything touches the store or the network; (2) the command; (3) one `scripting` log line
/// naming the command, its level, the outcome code and a count, never an address, id or subject.
///
/// Reads go straight to `seams.store`. Commands that change mail or open a window (later tasks) go
/// through the live `MailboxCoordinator`, which `mailbox()` hands back once a mailbox window is ready,
/// or nil when it cannot be made ready; `readyMailbox()` turns that nil into `.notReady`. `mailbox()`
/// may instead throw a `ScriptError` that says why (the app's bridge: no account at all), which the
/// caller gets as is.
@MainActor
public final class ScriptEngine {
    public struct Seams {
        public var store: MailStore
        public var compose: any MailComposing
        public var bodies: any BodyFetching
        public var attachments: any AttachmentFetching
        public var search: any Searching
        /// Each account's From addresses, which reply-all drops. The engine's own, not the coordinator's
        /// `sendAs`, which the window sets only once its `.task` runs, after the session is ready.
        public var sendAs: any SendAsListing

        public init(store: MailStore, compose: any MailComposing,
                    bodies: any BodyFetching, attachments: any AttachmentFetching, search: any Searching,
                    sendAs: any SendAsListing = NoSendAs()) {
            self.store = store; self.compose = compose
            self.bodies = bodies; self.attachments = attachments; self.search = search
            self.sendAs = sendAs
        }
    }

    static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "scripting")

    /// What every front door says when no account is signed in: none at all, or only the migrated
    /// placeholder row with no address (GRE-655 Task 6 ruling). The app's bridge throws it too.
    static let notReady = ScriptError(code: .notReady,
                                      message: "Farnsworth is not ready. Open it and sign in to an account, then try again.")

    nonisolated public static let noAccount = ScriptError(code: .notReady, message: "Add a Gmail account in Farnsworth first.")

    let consent: ScriptingConsent
    let loadSeams: @MainActor () async -> Seams?
    let mailbox: @MainActor () async throws -> MailboxCoordinator?
    /// Set by `run` after the permission check and before `dispatch`, so every command reads it.
    private var loaded: Seams?

    /// The seams this request runs against. Only `dispatch` and what it calls read this, and `run`
    /// calls `dispatch` only after `loaded` is set.
    var seams: Seams {
        guard let loaded else { preconditionFailure("ScriptEngine read its seams before run loaded them") }
        return loaded
    }

    var resolver: ScriptTargetResolver { ScriptTargetResolver(store: seams.store) }

    /// Seams already in hand (tests, and any caller that has them).
    public convenience init(consent: ScriptingConsent, seams: Seams,
                            mailbox: @escaping @MainActor () async throws -> MailboxCoordinator?) {
        self.init(consent: consent, loadSeams: { seams }, mailbox: mailbox)
    }

    /// `loadSeams` may wait (the app's bridge waits for a launching window to build them) and is
    /// awaited only AFTER the permission check: a request whose switch is off is refused at once, and
    /// nothing is loaded for it. Nil means not ready.
    public init(consent: ScriptingConsent, loadSeams: @escaping @MainActor () async -> Seams?,
                mailbox: @escaping @MainActor () async throws -> MailboxCoordinator?) {
        self.consent = consent
        self.loadSeams = loadSeams
        self.mailbox = mailbox
    }

    public func run(_ request: ScriptRequest) async -> Result<ScriptResult, ScriptError> {
        let outcome: Result<ScriptResult, ScriptError>
        if consent.allows(request.level) {
            if let seams = await loadSeams() {
                loaded = seams
                outcome = await dispatchCatching(request)
            } else {
                outcome = .failure(Self.notReady)
            }
        } else {
            outcome = .failure(ScriptError(code: .permission, message: Self.permissionMessage(request.level)))
        }
        let shown = redactedForLevelOne(request, outcome)
        Self.record(request, shown)
        return shown
    }

    private func dispatchCatching(_ request: ScriptRequest) async -> Result<ScriptResult, ScriptError> {
        let outcome: Result<ScriptResult, ScriptError>
        do {
            outcome = .success(try await dispatch(request))
        } catch let error as ScriptError {
            outcome = .failure(error)
        } catch {
            // Never the underlying error's text: a store or network error can carry an id or an address.
            outcome = .failure(ScriptError(code: .failed, message: "Farnsworth could not complete the command."))
        }
        return outcome
    }

    /// A level-1 command runs with no switch, so it must not tell its caller anything about the mailbox,
    /// errors included: a resolver error names accounts, labels or ids. Unless the read switch is on, a
    /// level-1 error keeps its CODE (found and not found stay distinguishable, by ruling) and swaps its
    /// message for a fixed one that names nothing. `noAccount` already names nothing and is the one
    /// message that tells the caller what to fix, so it passes as is.
    private func redactedForLevelOne(_ request: ScriptRequest,
                                     _ outcome: Result<ScriptResult, ScriptError>) -> Result<ScriptResult, ScriptError> {
        guard request.level == .open, case .failure(let error) = outcome, error != Self.noAccount,
              !consent.allows(.readOrganize) else {
            return outcome
        }
        return .failure(ScriptError(code: error.code, message: Self.levelOneMessage(error.code)))
    }

    static func levelOneMessage(_ code: ScriptErrorCode) -> String {
        switch code {
        case .usage: "Farnsworth could not run the command as given. With more than one account, name one with --account."
        case .notFound: "Farnsworth could not find that."
        case .ambiguous: "More than one account matches. Name one with --account."
        case .permission: "Farnsworth does not allow this command."
        case .notReady: "Farnsworth is not ready. Open it and sign in to an account, then try again."
        case .failed: "Farnsworth could not complete the command."
        }
    }

    /// One case per command. Later tasks add theirs here, each calling a method in its own extension.
    func dispatch(_ request: ScriptRequest) async throws -> ScriptResult {
        switch request {
        case .accounts: return try await accounts()
        case .labels(let account): return try await labels(account: account)
        case .list(let mailbox, let unreadOnly, let limit, let account):
            return try await list(mailbox: mailbox, unreadOnly: unreadOnly, limit: limit, account: account)
        case .search(let query, let limit, let account):
            return try await search(query: query, limit: limit, account: account)
        case .read(let id): return try await read(id)
        case .thread(let id): return try await thread(id)
        case .attachments(let id, let saveTo): return try await attachments(id, saveTo: saveTo)
        case .label(let id, let label): return try await organize(id, .label(label))
        case .unlabel(let id, let label): return try await organize(id, .unlabel(label))
        case .markRead(let id): return try await organize(id, .read(true))
        case .markUnread(let id): return try await organize(id, .read(false))
        case .star(let id): return try await organize(id, .star(true))
        case .unstar(let id): return try await organize(id, .star(false))
        case .archive(let id): return try await organize(id, .archive)
        case .moveToInbox(let id): return try await organize(id, .moveToInbox)
        case .open(let target): return try await open(target)
        case .check(let account): return try await check(account: account)
        case .draft(let compose): return try await draft(compose)
        case .reply(let id, let all, _, false): return try await openReply(id, all: all)
        case .saveDraft(let compose): return try await saveDraft(compose)
        case .send(let compose): return try await send(compose)
        case .reply(let id, let all, let body, true): return try await sendReply(id, all: all, body: body)
        case .sendDraft(let id): return try await sendDraft(id)
        default:
            throw ScriptError(code: .failed, message: "This version of Farnsworth cannot run \(request.name) yet.")
        }
    }

    /// The live coordinator, for commands that change mail or open a window. Reads never need it.
    func readyMailbox() async throws -> MailboxCoordinator {
        guard let coordinator = try await mailbox() else { throw Self.notReady }
        return coordinator
    }

    static func permissionMessage(_ level: ScriptLevel) -> String {
        switch level {
        case .open: "Farnsworth does not allow this command."
        case .readOrganize: "Turn on Settings > General > Other apps > Let other apps read and organize my mail."
        case .send: "Turn on Settings > General > Other apps > Let other apps send mail without asking."
        }
    }

    /// `limit` as every front door must apply it: at least 1, at most 200, whatever the caller sent.
    static func clamp(_ limit: Int) -> Int {
        min(max(limit, 1), CommandLineParser.maxLimit)
    }

    private static func record(_ request: ScriptRequest, _ outcome: Result<ScriptResult, ScriptError>) {
        let code: String
        let count: Int
        switch outcome {
        case .success(let result): code = "ok"; count = Self.count(result)
        case .failure(let error): code = error.code.rawValue; count = 0
        }
        log.notice("""
            command=\(request.name, privacy: .public) level=\(request.level.rawValue, privacy: .public) \
            outcome=\(code, privacy: .public) count=\(count, privacy: .public)
            """)
    }

    private static func count(_ result: ScriptResult) -> Int {
        switch result {
        case .ok: 0
        case .accounts(let v): v.count
        case .labels(let v): v.count
        case .messages(let v): v.count
        case .message: 1
        case .thread(let v): v.count
        case .attachments(let v): v.count
        case .queued: 1
        }
    }
}

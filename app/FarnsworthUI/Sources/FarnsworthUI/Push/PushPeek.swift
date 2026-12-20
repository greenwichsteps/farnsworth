import Foundation
import MailStore

/// What one push turns into (GRE-284 step 2).
public enum PeekResult: Equatable, Sendable {
    /// A banner: the title is the sender (or "Ana Lima and 2 others"), the body the subject.
    case show(title: String, body: String)
    /// Nothing to say: nothing added since the cursor qualifies (read, archived elsewhere, not
    /// Inbox when only Inbox notifies, sent by you), or a push key this Mac does not know.
    case empty
    /// Nothing to say, on purpose, and delivered like `.empty`: `reason` is "app" (the app is
    /// running and says it itself), "focus" (the account is paused by a Focus filter), "signin" or "fetch"
    /// (this account's expired sign-in, or Gmail being out of reach, already showed "New mail" once).
    case suppressed(reason: String)
    /// The generic "New mail" banner. `reason` is one of "nocursor", "expired", "signin", "fetch", "locked";
    /// a reason, never an address or a subject, is all that may be logged.
    case placeholder(reason: String)
}

/// The headers of one message, as much as a banner needs. GmailAPI is not visible to this package,
/// so `app/Shared/PushAdapters.swift` maps Gmail's message onto this.
public struct PeekMessage: Sendable {
    public let id: String
    public let labelIds: [String]
    public let from: String?
    public let subject: String?
    public let internalDate: Int64?

    public init(id: String, labelIds: [String], from: String?, subject: String?, internalDate: Int64?) {
        self.id = id; self.labelIds = labelIds; self.from = from
        self.subject = subject; self.internalDate = internalDate
    }
}

public enum PeekFetchError: Error, Sendable {
    /// Gmail no longer has the cursor's history (history.list answered 404).
    case historyExpired
    /// The refresh token is gone or refused; the extension may not ask the user.
    case signInExpired
    /// The shared token store cannot be read: the Mac has not been unlocked since boot (the
    /// data-protection keychain refuses reads until then; ruling R1, narrowed by R9).
    case locked
    /// No network, a 5xx, a deleted message, anything else.
    case other
}

/// The two Gmail calls a peek makes, and no others.
public struct PeekAPI: Sendable {
    /// `users.history.list` from `cursor`: the ids of messages added since, in history order, and
    /// the mailbox's newest history id when Gmail reports one.
    public var addedSince: @Sendable (_ cursor: String) async throws -> (added: [String], newHistoryId: String?)
    /// `users.messages.get?format=metadata` for From and Subject. Never a body.
    public var message: @Sendable (_ id: String) async throws -> PeekMessage
    /// `users.watch` again with these labels: answers when the renewed watch lapses (epoch ms). Nil where
    /// the caller cannot renew; the extension passes one (founder, 2026-12-17).
    public var rewatch: (@Sendable (_ labelIds: [String]) async throws -> Int64)?

    public init(addedSince: @escaping @Sendable (_ cursor: String) async throws -> (added: [String], newHistoryId: String?),
                message: @escaping @Sendable (_ id: String) async throws -> PeekMessage,
                rewatch: (@Sendable (_ labelIds: [String]) async throws -> Int64)? = nil) {
        self.addedSince = addedSince; self.message = message; self.rewatch = rewatch
    }
}

/// Turns one push (its key and Gmail history id) into a banner, nothing, or the placeholder. Pure
/// logic over `PushState` and `PeekAPI`; the notification extension supplies both.
public struct PushPeek: Sendable {
    /// Headers fetched for at most this many of the newest added messages.
    static let maxFetches = 10
    /// A watch with less than this left is renewed by the next push (founder, 2026-12-17). Gmail's watch
    /// lasts 7 days and only the running app re-armed it, so a Mac closed a week stopped getting pushes.
    static let renewWithin: TimeInterval = 2 * 24 * 60 * 60

    private let state: PushState
    private let api: @Sendable (PushAccountRef) -> PeekAPI
    private let now: @Sendable () -> Date
    /// What macOS says the Focus filter pauses now (ruling R8), or nil when it does not answer.
    /// The saved set (`PushState.paused()`, written by the app) goes stale when a Focus starts or
    /// ends while the app is quit, since macOS runs the filter's `perform()` only in a running app.
    private let currentPaused: @Sendable () async -> Set<String>?

    public init(state: PushState, now: @escaping @Sendable () -> Date = Date.init,
                currentPaused: @escaping @Sendable () async -> Set<String>? = { nil },
                api: @escaping @Sendable (PushAccountRef) -> PeekAPI) {
        self.state = state; self.now = now; self.currentPaused = currentPaused; self.api = api
    }

    /// `answer`, or nil when it has not answered within `limit`. The loser is not awaited: an
    /// answer that ignores cancellation (`.current` is a system call) cannot hold the push past the
    /// bound. It is cancelled and its late result dropped.
    public static func bounded(within limit: Duration,
                               _ answer: @escaping @Sendable () async -> Set<String>?) async -> Set<String>? {
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Set<String>?, Never>) in
            once.arm(continuation)
            let asking = Task { once.resume(await answer()) }
            Task {
                try? await Task.sleep(for: limit)
                if once.resume(nil) { asking.cancel() }
            }
        }
    }

    /// Resumes one continuation exactly once, whichever caller comes first.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Set<String>?, Never>?
        func arm(_ c: CheckedContinuation<Set<String>?, Never>) { lock.withLock { continuation = c } }
        /// True when this call was the one that resumed.
        @discardableResult
        func resume(_ value: Set<String>?) -> Bool {
            let c: CheckedContinuation<Set<String>?, Never>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            c?.resume(returning: value)
            return c != nil
        }
    }

    /// A result and the cursor move that goes with it, held until the result is delivered.
    public struct Prepared: Sendable {
        public let result: PeekResult
        /// What the banner carries for a click (`NewMailNotification.click`): its message, or only its
        /// account when it stands for several. Empty for anything but `.show`.
        public let userInfo: [String: String]
        private let advance: @Sendable () -> Void
        init(_ result: PeekResult, userInfo: [String: String] = [:], advance: @escaping @Sendable () -> Void = {}) {
            self.result = result; self.userInfo = userInfo; self.advance = advance
        }
        /// Moves the cursor past what `result` covered. Call it only when `result` is the one shown.
        public func commit() { advance() }
    }

    /// The result with its cursor move already made.
    public func peek(pushKey: String, historyId: String) async -> PeekResult {
        let prepared = await prepare(pushKey: pushKey, historyId: historyId)
        prepared.commit()
        return prepared.result
    }

    /// The notification extension's entry: the cursor moves past the fetched mail only on
    /// `commit()`, which the extension calls when this result wins the race with the timeout. A
    /// result that lost already showed "New mail", so the next push must still find that mail.
    /// Resets (no cursor, expired history) are made at once: they only name where to start.
    /// Order: fresh heartbeat (suppressed "app", before any listing), ref lookup, paused account
    /// (suppressed "focus"; asks `currentPaused` first), then the fetch. Wherever a keychain still sealed
    /// before the first unlock since boot would say "New mail", a heartbeat that is still present and at
    /// most 12 h old means the app is alive and catches up after unlock (ruling R6): suppressed "app",
    /// cursor untouched.
    public func prepare(pushKey: String, historyId: String) async -> Prepared {
        // First: the heartbeat is one known item, not a listing, and the ref lookup may list a group
        // that fails whole before the first unlock since boot. The running app banners (and sounds) for itself;
        // touching nothing leaves the cursor for it. This holds for an unknown key too.
        if state.appRunning(now: now(), within: PushState.appRunningWindow) {
            return Prepared(.suppressed(reason: "app"))
        }
        let ref: PushAccountRef
        switch state.lookup(pushKey: pushKey) {
        case .found(let found): ref = found
        case .absent: return Prepared(.empty)
        // Before the first unlock since boot the keychain refuses reads: say "New mail" rather than nothing.
        case .unreadable: return locked()
        }
        // A paused account is silent, and what it missed is not banners later: move on at once.
        // macOS's answer, when it gives one, is the paused set (and is saved for the next push);
        // otherwise the saved set, as the app last wrote it.
        let paused: Set<String>
        if let answer = await currentPaused() {
            paused = answer
            state.setPaused(answer)
        } else {
            paused = state.paused()
        }
        if paused.contains(ref.accountID) {
            state.setCursor(historyId, accountID: ref.accountID)
            return Prepared(.suppressed(reason: "focus"))
        }
        guard let cursor = state.cursor(accountID: ref.accountID) else {
            state.setCursor(historyId, accountID: ref.accountID)
            return Prepared(.placeholder(reason: "nocursor"))
        }
        let peekAPI = api(ref)

        let added: [String]
        let newHistoryId: String?
        do {
            (added, newHistoryId) = try await peekAPI.addedSince(cursor)
        } catch let error as PeekFetchError {
            switch error {
            case .historyExpired:
                state.setCursor(historyId, accountID: ref.accountID)
                return Prepared(.placeholder(reason: "expired"))
            case .signInExpired:
                // Once per account until the app registers it again (review 5-notifications-relay
                // #3): with the sign-in gone, every read or archive elsewhere still pushes for days.
                if state.signInShown(accountID: ref.accountID) { return Prepared(.suppressed(reason: "signin")) }
                let state = self.state, accountID = ref.accountID
                return Prepared(.placeholder(reason: "signin"), advance: { state.setSignInShown(accountID: accountID) })
            case .locked: return locked()
            case .other: return unreadableMail(ref)
            }
        } catch {
            return unreadableMail(ref)
        }

        await renewWatchIfDue(ref, peekAPI)

        let advanceTo = newHistoryId ?? historyId
        var seen = Set<String>()
        let distinct = added.filter { seen.insert($0).inserted }
        let candidates = Array(distinct.suffix(Self.maxFetches))

        // Fetched together, kept in history order. A message that cannot be fetched (deleted
        // meanwhile) is skipped; the push fails only when none can be.
        let fetched: [PeekMessage?] = await withTaskGroup(of: (Int, PeekMessage?).self) { group in
            for (index, id) in candidates.enumerated() {
                group.addTask { (index, try? await peekAPI.message(id)) }
            }
            var out = [PeekMessage?](repeating: nil, count: candidates.count)
            for await (index, message) in group { out[index] = message }
            return out
        }
        if !candidates.isEmpty, fetched.allSatisfy({ $0 == nil }) {
            return unreadableMail(ref)
        }
        state.setFetchShown(false, accountID: ref.accountID)

        let qualifying = fetched.enumerated().compactMap { index, message -> (Int, PeekMessage)? in
            guard let message, Self.qualifies(message, inboxOnly: ref.inboxOnly,
                                              hiddenFromInbox: ref.hiddenFromInbox ?? []) else { return nil }
            return (index, message)
        }
        let state = self.state, accountID = ref.accountID
        // Mail a banner already went up for (a push that lost its cursor move, or the app's own).
        let already = Set(state.bannered(accountID: accountID))
        let fresh = qualifying.filter { !already.contains($0.1.id) }
        guard !fresh.isEmpty else {
            return Prepared(.empty, advance: { state.setCursor(advanceTo, accountID: accountID) })
        }
        let shownIDs = fresh.map(\.1.id)
        let advance: @Sendable () -> Void = {
            state.addBannered(shownIDs, accountID: accountID)
            state.setCursor(advanceTo, accountID: accountID)
        }

        // Newest first: highest internalDate (none counts oldest); a tie goes to the later in history.
        let ordered = fresh.sorted {
            let a = $0.1.internalDate ?? Int64.min, b = $1.1.internalDate ?? Int64.min
            return a != b ? a > b : $0.0 > $1.0
        }.map(\.1)
        let newest = ordered[0]

        let sender = DisplayName.from(newest.from ?? "")
        var title = sender.isEmpty ? "Unknown sender" : sender
        if ordered.count > 1 {
            let others = ordered.count - 1
            title += " and \(others) \(others == 1 ? "other" : "others")"
        }
        let subject = RFC2047.decode(newest.subject ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // For several, no one message is what the banner is about: a click goes to the account's Inbox.
        let userInfo = ordered.count == 1
            ? NewMailNotification.userInfo(for: MessageRef(accountId: accountID, id: newest.id))
            : NewMailNotification.userInfo(forAccount: accountID)
        return Prepared(.show(title: title, body: subject.isEmpty ? "(no subject)" : subject), userInfo: userInfo,
                        advance: advance)
    }

    /// Gmail could not be read. Each push is its own notification, so "New mail" goes up once per account
    /// until Gmail answers again; the cursor stays, so the push that gets through names what was missed.
    private func unreadableMail(_ ref: PushAccountRef) -> Prepared {
        if state.fetchShown(accountID: ref.accountID) { return Prepared(.suppressed(reason: "fetch")) }
        let state = self.state, accountID = ref.accountID
        return Prepared(.placeholder(reason: "fetch"), advance: { state.setFetchShown(true, accountID: accountID) })
    }

    /// The answer before the first unlock since boot (R1, narrowed by R9: tokens are readable on a
    /// locked Mac after that): nothing when the app is alive but napping (R6), else "New mail".
    /// Neither moves the cursor.
    /// Renews the account's watch when it has under `renewWithin` left, with the labels it was armed with.
    /// Runs only after this push's history read worked, so the token is good; a failure keeps the old
    /// record, so the next push tries again. Never changes what this push shows.
    private func renewWatchIfDue(_ ref: PushAccountRef, _ peekAPI: PeekAPI) async {
        guard let rewatch = peekAPI.rewatch, let watch = state.watch(accountID: ref.accountID) else { return }
        let left = TimeInterval(watch.expiresAt) / 1000 - now().timeIntervalSince1970
        guard left < Self.renewWithin else { return }
        guard let expiresAt = try? await rewatch(watch.labelIds) else { return }
        state.setWatch(PushWatch(expiresAt: expiresAt, labelIds: watch.labelIds), accountID: ref.accountID)
    }

    private func locked() -> Prepared {
        state.appAlive(now: now()) ? Prepared(.suppressed(reason: "app")) : Prepared(.placeholder(reason: "locked"))
    }

    /// The running app's rule (`allMailArrivalsFilter` in MailStore+MessageList.swift): SENT is
    /// excluded unless the message is also in INBOX (mail to yourself, or to a list you are on). For
    /// "Inbox only", the Inbox the app lists (`unreadInboxMessages`): a message in a tab the account's
    /// Categorized Inbox splits out is not in it (review 5-notifications-relay #2).
    private static func qualifies(_ message: PeekMessage, inboxOnly: Bool, hiddenFromInbox: [String]) -> Bool {
        let labels = Set(message.labelIds)
        guard labels.contains("UNREAD") else { return false }
        if !labels.isDisjoint(with: ["DRAFT", "SPAM", "TRASH"]) { return false }
        if labels.contains("SENT"), !labels.contains("INBOX") { return false }
        guard inboxOnly else { return true }
        return labels.contains("INBOX") && labels.isDisjoint(with: hiddenFromInbox)
    }
}
